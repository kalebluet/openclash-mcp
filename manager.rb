require "yaml"
require "json"
require "digest"
require "securerandom"
require "tempfile"
require "fileutils"
require "webrick"
require_relative "subscriptions"

class ConfigManager
  TYPES = %w[DOMAIN DOMAIN-SUFFIX DOMAIN-KEYWORD].freeze
  DOMAIN = /\A[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?\z/i
  PRESETS = {
    "wechat" => %w[qq.com wechat.com servicewechat.com qpic.cn qlogo.cn gtimg.com tencent.com tenpay.com].map { |d| ["DOMAIN-SUFFIX", d, "DIRECT"] },
    "duolingo" => %w[duolingo.com duolingo.cn].map { |d| ["DOMAIN-SUFFIX", d, "DIRECT"] },
    "china" => [["DOMAIN-SUFFIX", "cn", "DIRECT"], ["GEOIP", "CN", "DIRECT"]]
  }.freeze

  def initialize(root, only: nil)
    @root = root
    @only = only
  end

  def names
    candidates = @only ? [File.join(@root, @only)] : Dir.glob(File.join(@root, "*.{yaml,yml}"))
    candidates.reject { |path| File.symlink?(path) }.select { |path| File.file?(path) }.map { |path| File.basename(path) }.sort
  end

  def self.validate_yaml_structure(raw)
    documents = Psych.parse_stream(raw).children
    raise ArgumentError, "配置必须只有一个 YAML 文档" unless documents.size == 1
    pending = documents
    until pending.empty?
      node = pending.pop
      if node.is_a?(Psych::Nodes::Mapping)
        keys = node.children.each_slice(2).map(&:first).grep(Psych::Nodes::Scalar)
        repeated = keys.group_by(&:value).values.find { |entries| entries.size > 1 }
        raise ArgumentError, "YAML 第 #{repeated.last.start_line + 1} 行存在重复键" if repeated
      end
      pending.concat(Array(node.children))
    end
  end

  def read(name)
    raise ArgumentError, "找不到配置文件" unless names.include?(name)
    path = File.join(@root, name)
    raw = File.binread(path).force_encoding(Encoding::UTF_8)
    self.class.validate_yaml_structure(raw)
    data = YAML.safe_load(raw, permitted_classes: [Symbol], aliases: true)
    rules = data.fetch("rules")
    raise ArgumentError, "rules 必须是字符串列表" unless rules.is_a?(Array) && rules.all? { |rule| rule.is_a?(String) }
    { path: path, raw: raw, data: data, rules: rules, groups: data.fetch("proxy-groups", []).map { |group| group.fetch("name") } }
  end

  def list
    names.map do |name|
      config = read(name)
      { name: name, count: config[:rules].size, groups: config[:groups], fallback: config[:rules].find { |rule| rule.start_with?("MATCH,") }&.split(",", 2)&.last&.strip }
    rescue ArgumentError, KeyError, Psych::Exception => error
      { name: name, error: error.class.name }
    end
  end

  def changes(request)
    files = request.fetch("files")
    raise ArgumentError, "请选择配置文件" unless files.is_a?(Array) && !files.empty?
    files.uniq.map do |name|
      config = read(name)
      desired = requested_rules(request, name)
      unknown = desired.map(&:last).uniq - (config[:groups] + %w[DIRECT REJECT])
      raise ArgumentError, "配置缺少代理组 #{unknown.join('、')}" unless unknown.empty?
      edit(config, name, desired)
    rescue ArgumentError, KeyError, Psych::Exception => error
      { name: name, error: error.is_a?(Psych::Exception) ? "无法解析 YAML" : error.message }
    end
  end

  def requested_rules(request, name)
    preset = request["preset"]
    return PRESETS.fetch(preset) if PRESETS.key?(preset)
    target = request.fetch("targets", {}).fetch(name, request["target"]).to_s
    if preset == "ai"
      source = names.find { |file| file.match?(/\ATrump.*\.ya?ml\z/i) }
      raise ArgumentError, "找不到 Trump AI 规则来源" unless source
      target = "AInet" if target.empty?
      return read(source)[:rules].map do |rule|
        kind, domain, group = rule.split(",").map(&:strip)
        [kind, domain, target] if TYPES.include?(kind) && group == "AInet"
      end.compact.uniq.tap { |rules| raise ArgumentError, "Trump 没有 AI 域名规则" if rules.empty? }
    end

    kind = request["kind"]
    raise ArgumentError, "请选择域名匹配方式" unless TYPES.include?(kind)
    domains = request.fetch("domains", "").split(/[\s,，]+/).map { |value| value.downcase.delete_suffix(".") }.reject(&:empty?).uniq
    raise ArgumentError, "请输入有效的域名或关键词" if domains.empty? || domains.any? { |value| !DOMAIN.match?(value) || value.include?("..") }
    raise ArgumentError, "请选择目标策略" if target.empty?
    domains.map { |domain| [kind, domain, target] }
  end

  def edit(config, name, desired)
    raw = config.fetch(:raw)
    rules = config.fetch(:rules)
    document = Psych.parse(raw)
    sequence = document.root.children.each_slice(2).find { |key, _| key.respond_to?(:value) && key.value == "rules" }&.last
    unless sequence.is_a?(Psych::Nodes::Sequence) && sequence.style == Psych::Nodes::Sequence::BLOCK &&
           sequence.children.size == rules.size && sequence.children.all? { |node| node.is_a?(Psych::Nodes::Scalar) && node.start_line == node.end_line }
      raise ArgumentError, "仅支持每行一条的 YAML rules 列表"
    end
    lines = raw.lines
    newline = raw.include?("\r\n") ? "\r\n" : "\n"
    existing = rules.each_with_object({}) do |rule, lookup|
      kind, value, target = rule.split(",", 4).map(&:strip)
      next unless value && target
      (lookup[[kind, value.downcase]] ||= []) << target
    end
    wanted = desired.each_with_object([]) do |(kind, value, target), additions|
      current = existing.fetch([kind, value.downcase], [])
      if !current.empty? && current.first != target
        raise ArgumentError, "#{kind},#{value} 已指向 #{current.first}，保留现有规则"
      end
      additions << [kind, value, target].join(",") if current.empty?
    end
    if wanted.empty?
      return { name: name, added: [], revision: revision(raw, raw), original: Digest::SHA256.hexdigest(raw), output: raw }
    end
    raise ArgumentError, "找不到可插入规则的位置" if sequence.children.empty?
    fallback = rules.index { |rule| rule.start_with?("MATCH,") } || rules.size
    domain_fallback = rules.index { |rule| rule.start_with?("GEOIP,", "MATCH,") } || rules.size
    insertions = wanted.group_by do |rule|
      kind, value, = rule.split(",", 3)
      next fallback if kind == "GEOIP" || value == "cn" && kind == "DOMAIN-SUFFIX"
      # Use a subdomain for suffix rules so a more specific apex override stays first.
      host = case kind
      when "DOMAIN-SUFFIX" then "rule-check.#{value}"
      when "DOMAIN-KEYWORD" then "rule-check-#{value}.example"
      else value
      end
      match = match_domain(rules, host)
      [domain_fallback, match[:line] ? match[:line] - 1 : rules.size].min
    end
    expected_rules = rules.dup
    insertions.keys.sort.reverse_each do |index|
      additions = insertions.fetch(index)
      anchor = sequence.children[index]
      line_index = anchor ? anchor.start_line : sequence.children.last.end_line + 1
      style = lines.fetch((anchor || sequence.children.last).start_line)
      indent = style[/\A *-/]
      raise ArgumentError, "无法识别 rules 缩进" unless indent
      quoted = style.match?(/\A *- *['"]/)
      new_lines = additions.map { |rule| "#{indent} #{quoted ? "'#{rule.gsub("'", "''")}'" : rule}#{newline}" }
      lines[-1] += newline if line_index == lines.size && !lines.last.end_with?("\n")
      lines.insert(line_index, *new_lines)
      expected_rules.insert(index, *additions)
    end
    output = lines.join
    rules.each do |existing|
      kind, domain, target = existing.split(",", 3).map(&:strip)
      next unless %w[DOMAIN DOMAIN-SUFFIX].include?(kind) && domain && target
      host = kind == "DOMAIN" ? domain.downcase : "rule-check.#{domain.downcase}"
      old_match = match_domain(rules, host)
      next unless old_match[:rule] == existing
      new_match = match_domain(expected_rules, host)
      next if new_match[:target] == target
      new_kind, new_domain, = new_match[:rule].to_s.split(",", 3)
      # A more specific addition is an intentional exception to a broader existing rule.
      if kind == "DOMAIN-SUFFIX" && %w[DOMAIN DOMAIN-SUFFIX].include?(new_kind)
        next if new_domain.downcase.end_with?(".#{domain.downcase}")
      end
      raise ArgumentError, "新增规则会改变 #{kind},#{domain} 原有的 #{target} 策略"
    end
    unless YAML.safe_load(output, permitted_classes: [Symbol], aliases: true) == config[:data].merge("rules" => expected_rules)
      raise ArgumentError, "修改后验证失败，文件未写入"
    end
    { name: name, added: wanted, revision: revision(raw, output), original: Digest::SHA256.hexdigest(raw), output: output }
  end

  def revision(raw, output)
    Digest::SHA256.hexdigest(Digest::SHA256.digest(raw) + Digest::SHA256.digest(output))
  end

  def match_domain(rules, host)
    skipped = []
    rules.each_with_index do |rule, index|
      kind, value, target = rule.split(",", 4).map(&:strip)
      matched = case kind
      when "DOMAIN" then host == value&.downcase
      when "DOMAIN-SUFFIX" then value && (host == value.downcase || host.end_with?("." + value.downcase))
      when "DOMAIN-KEYWORD" then value && host.include?(value.downcase)
      when "MATCH" then target = value; true
      else
        skipped << kind
        false
      end
      return { rule: rule, target: target, line: index + 1, skipped: skipped.uniq } if matched
    end
    { skipped: skipped.uniq }
  end

  def inspect_domain(request)
    host = request.fetch("host", "").strip.downcase.delete_suffix(".")
    raise ArgumentError, "请输入域名，例如 zh-cn.duolingo.com" unless DOMAIN.match?(host) && !host.include?("..")
    Array(request["files"]).uniq.map do |name|
      { name: name }.merge(match_domain(read(name)[:rules], host))
    end
  end

  def apply(request)
    plan = changes(request)
    raise ArgumentError, "请先解决预览中的错误" if plan.any? { |item| item[:error] }
    raise ArgumentError, "配置已变化，请重新预览" unless plan.all? { |item| request.fetch("revisions", {})[item[:name]] == item[:revision] }
    changed = plan.reject { |item| item[:added].empty? }
    return { files: [], backup: nil } if changed.empty?
    backup = File.join(@root, ".config-manager-backups", "#{Time.now.strftime('%Y%m%d-%H%M%S')}-#{SecureRandom.hex(3)}")
    FileUtils.mkdir_p(backup, mode: 0o700)
    originals = changed.to_h do |item|
      path = read(item[:name]).fetch(:path)
      raw = File.binread(path)
      raise ArgumentError, "配置已变化，请重新预览" unless Digest::SHA256.hexdigest(raw) == item[:original]
      File.open(File.join(backup, item[:name]), "wb", 0o600) { |file| file.write(raw) }
      [path, raw]
    end
    written = []
    changed.each do |item|
      path = File.join(@root, item[:name])
      raise ArgumentError, "配置已变化，请重新预览" unless File.binread(path) == originals.fetch(path)
      replace(path, item[:output])
      written << path
    end
    { files: changed.map { |item| item[:name] }, backup: backup }
  rescue StandardError
    written&.reverse_each { |path| replace(path, originals.fetch(path)) }
    raise
  end

  def replace(path, contents)
    Tempfile.create([".config-manager-", ".tmp"], File.dirname(path)) do |file|
      file.binmode
      file.chmod(File.stat(path).mode & 0o777)
      file.write(contents)
      file.flush
      file.fsync
      File.rename(file.path, path)
    end
  end
end

if $PROGRAM_NAME == __FILE__
  port = Integer(ENV.fetch("CONFIG_MANAGER_PORT", "8765"))
  manager = ConfigManager.new(__dir__, only: "default-template.yaml")
  subscriptions = SubscriptionImport.new(manager)
  ui = File.join(__dir__, "index.html")
  lock = Mutex.new
  token = SecureRandom.hex(24)
  server = WEBrick::HTTPServer.new(BindAddress: "127.0.0.1", Port: port, AccessLog: [], Logger: WEBrick::Log.new($stderr, WEBrick::Log::WARN))
  server.mount_proc("/") do |req, res|
    res["Cache-Control"] = "no-store"
    res["X-Content-Type-Options"] = "nosniff"
    if req["host"] != "127.0.0.1:#{port}"
      res.status = 403
    elsif req.path == "/" && req.request_method == "GET"
      res["Content-Type"] = "text/html; charset=utf-8"
      res.body = File.read(ui).sub("__LOCAL_TOKEN__", token)
    elsif req.path == "/api/configs" && req.request_method == "GET"
      res["Content-Type"] = "application/json"
      res.body = JSON.generate(manager.list)
    elsif req.request_method == "POST" && req["x-config-token"] == token
      res["Content-Type"] = "application/json"
      max_request = req.path == "/api/subscription/preview" ? SubscriptionImport::MAX_BYTES * 6 + 65_536 : 65_536
      raise ArgumentError, "请求过大" if req.body.to_s.bytesize > max_request
      params = JSON.parse(req.body.to_s)
      data = lock.synchronize do
        case req.path
        when "/api/preview" then manager.changes(params).map { |item| item.reject { |key, _| %i[output original].include?(key) } }
        when "/api/apply" then manager.apply(params)
        when "/api/match" then manager.inspect_domain(params)
        when "/api/subscription/preview" then subscriptions.prepare(params.merge("template" => SubscriptionImport::DEFAULT_TEMPLATE))
        when "/api/subscription/export" then subscriptions.export(params)
        else raise ArgumentError, "未知请求"
        end
      end
      res.body = JSON.generate(data)
    else
      res.status = 404
    end
  rescue ArgumentError, KeyError, JSON::ParserError => error
    res.status = 422
    res["Content-Type"] = "application/json"
    res.body = JSON.generate(error: error.message)
  rescue StandardError => error
    warn error.class
    res.status = 500
    res["Content-Type"] = "application/json"
    res.body = JSON.generate(error: "操作失败，请检查配置文件格式和写入权限")
  end
  trap("INT") { server.shutdown }
  trap("TERM") { server.shutdown }
  puts "http://127.0.0.1:#{port}"
  $stdout.flush
  server.start
end
