require "base64"
require "ipaddr"
require "open3"
require "resolv"
require "timeout"
require "uri"

class SubscriptionImport
  DEFAULT_TEMPLATE = "@default".freeze
  REGION_NAMES = {
    "US" => /🇺🇸|美国|美國|United States|Los Angeles|Seattle|Silicon Valley|San Jose|New York|Dallas|\bUS(?:A)?(?=\d|\b)/i,
    "HK" => /🇭🇰|香港|Hong\s*Kong|\bHK(?=\d|\b)/i,
    "TW" => /🇹🇼|台湾|臺灣|Taiwan|Taipei|\bTW(?=\d|\b)/i,
    "JP" => /🇯🇵|日本|Japan|Tokyo|Osaka|\bJP(?=\d|\b)/i,
    "KR" => /🇰🇷|韩国|韓國|Korea|Seoul|\bKR(?=\d|\b)/i,
    "SG" => /🇸🇬|新加坡|Singapore|\bSG(?=\d|\b)/i,
  }.freeze
  MAX_BYTES = 6 * 1024 * 1024
  BUILTINS = %w[DIRECT REJECT REJECT-DROP PASS COMPATIBLE].freeze
  NON_PUBLIC = %w[
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16
    172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15
    198.51.100.0/24 203.0.113.0/24 224.0.0.0/3
    ::/96 ::ffff:0:0/96 64:ff9b::/96 100::/64 2001:db8::/32
    fc00::/7 fe80::/10 ff00::/8
  ].map { |block| IPAddr.new(block) }.freeze

  def initialize(manager, fetcher: nil)
    @manager = manager
    @fetcher = fetcher || method(:download)
  end

  def prepare(request)
    template = request.fetch("template")
    source = read_template(template)
    validate_template(source)
    source_yaml = request["source_yaml"]
    if source_yaml.nil?
      url = request["url"]
      raise ArgumentError, "请输入 HTTPS 订阅地址" unless url.is_a?(String) && !url.strip.empty?
      source_yaml = @fetcher.call(url.strip)
    end
    raise ArgumentError, "本地 YAML 内容无效" unless source_yaml.is_a?(String)
    nodes = parse(source_yaml)
    group_names = source.fetch(:groups)
    names = nodes.map { |node| node.fetch("name") }
    collisions = names & (group_names + BUILTINS)
    raise ArgumentError, "订阅节点名与现有策略重名：#{collisions.join('、')}" unless collisions.empty?
    groups = source[:data].fetch("proxy-groups").map do |group|
      members = group.fetch("proxies", [])
      missing = members - (names + group_names + BUILTINS)
      next if missing.empty?
      name = group.fetch("name")
      slot = missing.find { |member| member.start_with?("@订阅:") }
      candidates = slot ? suggest(names, slot.split(":", 2).last) : []
      candidates = ["REJECT"] if name == "HBO" && candidates.empty?
      if slot && candidates.empty? && !%w[AInet SGnet HBO].include?(name) && group_names.include?("自动选择")
        candidates = name == "自动选择" ? names : ["自动选择"]
      end
      { name: name, missing: slot ? [] : missing, dropped: missing, candidates: candidates, retained: members - missing,
        allow_auto: slot && !%w[自动选择 HBO].include?(name) && group_names.include?("自动选择") }
    end.compact
    ticket = SecureRandom.hex(24)
    @pending = { ticket: ticket, template: template, revision: Digest::SHA256.hexdigest(source[:raw]),
                 nodes: nodes, groups: groups, expires: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 600 }
    { ticket: ticket, names: names, groups: groups.map { |group| group.reject { |key, _| key == :dropped } }, old_count: source[:data].fetch("proxies").size }
  end

  def export(request)
    pending = @pending
    unless pending && pending[:ticket] == request["ticket"] && pending[:expires] > Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @pending = nil if pending && pending[:expires] <= Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise ArgumentError, "订阅预览已过期，请重新读取"
    end
    template = read_template(pending[:template])
    raise ArgumentError, "模板已修改，请重新读取订阅" unless pending[:revision] == Digest::SHA256.hexdigest(template[:raw])
    replacement = request.fetch("assignments", {})
    raise ArgumentError, "分组映射格式无效" unless replacement.is_a?(Hash)
    nodes = pending[:nodes]
    names = nodes.map { |node| node.fetch("name") }
    groups = template[:data].fetch("proxy-groups").map do |group|
      affected = pending[:groups].find { |entry| entry[:name] == group["name"] }
      next group unless affected
      picked = replacement.fetch(group["name"], affected[:candidates])
      allowed = affected[:allow_auto] ? names + ["自动选择"] : names
      if group["name"] == "HBO"
        allowed = suggest(names, "HBO")
        allowed = ["REJECT"] if allowed.empty?
        raise ArgumentError, "HBO 不能选择日本、韩国或自动选择组" if picked.is_a?(Array) && !(picked - allowed).empty?
      end
      unless picked.is_a?(Array) && !picked.empty? && (picked - allowed).empty?
        raise ArgumentError, "请为「#{group['name']}」选择至少一个新节点"
      end
      old = group.fetch("proxies")
      first = old.index(affected[:dropped].first)
      group.merge("proxies" => (old.take(first) + picked + old.drop(first).reject { |name| affected[:dropped].include?(name) }).uniq)
    end
    filter_hbo!(nodes, groups)
    updated = selectable_config(template[:data].merge("proxies" => nodes, "proxy-groups" => groups))
    yaml = YAML.dump(updated)
    unless YAML.safe_load(yaml, permitted_classes: [Symbol], aliases: true) == updated
      raise ArgumentError, "生成结果未通过 YAML 校验"
    end
    filename = pending[:template] == DEFAULT_TEMPLATE ? "通用分流" : File.basename(pending[:template], File.extname(pending[:template]))
    { filename: "#{filename}-订阅更新.yaml", yaml: yaml }
  end

  # Keep rule targets stable. Only the inner group performs latency tests.
  def selectable_config(config)
    nodes = config.fetch("proxies")
    groups = config.fetch("proxy-groups")
    reserved = (nodes + groups).map { |entry| entry.fetch("name") }
    selectors = groups.map { |group| group["name"] if group["type"] == "select" }.compact
    expanded = groups.flat_map do |group|
      name = group.fetch("name")
      members = group.fetch("proxies", [])
      next [group] unless group["type"] == "url-test" && members.size > 1
      next [group] if selectors.any? { |parent| name == "#{parent} · 自动" }
      auto = "#{name} · 自动"
      raise ArgumentError, "自动组名称与节点或策略组重名：#{auto}" if reserved.include?(auto)
      [{"name" => name, "type" => "select", "proxies" => [auto] + members},
       group.merge("name" => auto)]
    end
    validate_references(nodes, expanded)
    profile = config.fetch("profile", {}).merge("store-selected" => true)
    config.merge("proxy-groups" => expanded, "profile" => profile)
  end

  # Keep a regional shortcut only if every route through it is eligible.
  def filter_hbo!(nodes, groups)
    by_name = groups.to_h { |g| [g.fetch("name"), g] }
    hbo = by_name["HBO"]
    return unless hbo
    eligible = suggest(nodes.map { |n| n.fetch("name") }, "HBO")
    safe = lambda do |name, path|
      return true if eligible.include?(name)
      group = by_name[name]
      return false if !group || path.include?(name) || name == "自动选择" || group["use"] || group["include-all"] || group["include-all-proxies"]
      members = group.fetch("proxies", [])
      !members.empty? && members.all? { |member| safe.call(member, path + [name]) }
    end
    hbo["proxies"] = hbo.fetch("proxies").select { |name| safe.call(name, ["HBO"]) }
    hbo["proxies"] = ["REJECT"] if hbo["proxies"].empty?
  end

  private

  def read_template(name)
    return @manager.read(name) unless name == DEFAULT_TEMPLATE
    raw = File.read(File.join(__dir__, "default-template.yaml"))
    ConfigManager.validate_yaml_structure(raw)
    data = YAML.safe_load(raw, permitted_classes: [Symbol], aliases: true)
    { raw: raw, data: data, groups: data.fetch("proxy-groups").map { |group| group.fetch("name") } }
  end

  def suggest(names, region)
    if region == "HBO"
      return names.reject do |name|
        REGION_NAMES["JP"].match?(name) || REGION_NAMES["KR"].match?(name) ||
          /东京|東京|大阪|首尔|首爾|釜山|일본|한국|日本|福冈|福岡|名古屋|Busan|Fukuoka|Nagoya|(?<![a-z])(?:jpn?|kor|kr|tyo|nrt|kix|icn)(?![a-z])/i.match?(name)
      end
    end
    return names if region == "ALL"
    return names.reject { |name| REGION_NAMES.values.any? { |pattern| pattern.match?(name) } } if region == "OTHER"
    return names.select { |name| %w[JP KR US].any? { |key| REGION_NAMES.fetch(key).match?(name) } } if region == "JP-KR-US"
    names.select { |name| REGION_NAMES.fetch(region).match?(name) }
  end

  def validate_references(nodes, groups)
    graph = {}
    nodes.each { |node| graph[node.fetch("name")] = [node["dialer-proxy"]].compact }
    groups.each do |group|
      name = group.fetch("name")
      members = group.fetch("proxies", [])
      unless members.is_a?(Array) && (!members.empty? || group["include-all"] == true || group["include-all-proxies"] == true)
        raise ArgumentError, "代理组「#{name}」缺少可用节点"
      end
      graph[name] = members
    end
    known = graph.keys + BUILTINS
    finished = {}
    active = {}
    visit = lambda do |name|
      return if finished[name] || BUILTINS.include?(name)
      raise ArgumentError, "分组或拨号代理存在循环引用：#{name}" if active[name]
      active[name] = true
      graph.fetch(name).each do |member|
        raise ArgumentError, "「#{name}」引用了不存在的代理组或节点" unless known.include?(member)
        visit.call(member)
      end
      active.delete(name)
      finished[name] = true
    end
    graph.each_key { |name| visit.call(name) }
  end

  def validate_template(source)
    data = source.fetch(:data)
    raise ArgumentError, "此入口需要模板使用内联 proxies" unless data["proxies"].is_a?(Array) && data["proxy-providers"].to_h.empty?
    groups = source[:groups]
    raise ArgumentError, "此模板没有可用代理组" if groups.empty?
    raise ArgumentError, "模板包含重名代理组" unless groups.uniq == groups && (groups & BUILTINS).empty?
  end

  def parse(body)
    raise ArgumentError, "订阅内容过大" if body.bytesize > MAX_BYTES
    stripped = body.lstrip
    if stripped.match?(/\A<(?:!doctype|html|head|body)\b/i)
      raise ArgumentError, "订阅返回了网页，可能是登录页或验证页。请使用 Clash / Mihomo 专用订阅链接"
    end
    compact = stripped.gsub(/\s/, "")
    decoded = compact.match?(/\A[A-Za-z0-9+_\/-]+={0,2}\z/) ? Base64.decode64(compact.tr("-_", "+/")) : ""
    node_url = /\A(?:ssr?|vmess|vless|trojan|hysteria2?|hy2|tuic|socks5|wireguard):\/\//i
    if stripped.match?(node_url) || decoded.lstrip.match?(node_url)
      raise ArgumentError, "订阅返回了通用节点链接。请在服务商后台选择 Clash / Mihomo 格式，或上传导出的 YAML"
    end
    ConfigManager.validate_yaml_structure(body)
    data = YAML.safe_load(body, aliases: false)
    nodes = data["proxies"] if data.is_a?(Hash)
    if nodes.nil? && data.is_a?(Hash) && data.key?("proxy-providers")
      raise ArgumentError, "订阅只引用了外部 proxy-providers。请选择内联节点导出，或上传包含 proxies 的 YAML"
    end
    unless nodes.is_a?(Array) && nodes.size.between?(1, 4000)
      raise ArgumentError, "没有找到有效的 proxies 节点列表。请使用 Clash / Mihomo YAML 订阅，或上传已有的配置"
    end
    nodes = nodes.each_with_index.map do |node, index|
      if node.is_a?(Hash) && node["port"].is_a?(String) && node["port"].match?(/\A[0-9]{1,5}\z/)
        node = node.merge("port" => node["port"].to_i)
      end
      raise ArgumentError, "第 #{index + 1} 个节点的名称、类型、服务器地址或端口无效" unless valid_node?(node)
      node
    end
    names = nodes.map { |node| node["name"] }
    raise ArgumentError, "订阅包含重名节点" unless names.uniq == names
    nodes
  rescue Psych::Exception
    raise ArgumentError, "订阅无法解析，请使用 Clash / Mihomo YAML 订阅地址"
  end

  def valid_node?(node)
    node.is_a?(Hash) &&
      %w[name type].all? { |key| node[key].is_a?(String) && !node[key].strip.empty? && !node[key].match?(/[\x00-\x1f]/) } &&
      node["server"].is_a?(String) && !node["server"].strip.empty? &&
      node["port"].is_a?(Integer) && node["port"].between?(1, 65_535)
  end

  def download(url)
    4.times do
      uri = URI.parse(url)
      unless uri.scheme == "https" && uri.hostname && !uri.userinfo && !uri.fragment && url.bytesize <= 8192
        raise ArgumentError, "请输入有效的 HTTPS 订阅地址"
      end
      addresses = public_addresses(uri.hostname)
      Tempfile.create("subscription") do |file|
        settings = "url = #{JSON.generate(url)}\n"
        metadata = nil
        status = nil
        addresses.take(3).each do |address|
          mapping = "#{uri.hostname}:#{uri.port}:#{address.include?(':') ? "[#{address}]" : address}"
          metadata, _, status = Open3.capture3(
            "/usr/bin/curl", "-q", "--config", "-", "--silent", "--globoff", "--proto", "=https", "--noproxy", "*",
            "--resolve", mapping, "--connect-timeout", "5", "--max-time", "12", "--max-filesize", MAX_BYTES.to_s,
            "--user-agent", "Clash.Meta", "--output", file.path, "--write-out", "%{http_code}\n%{redirect_url}",
            stdin_data: settings
          )
          break if status.success? || ![7, 28, 35, 52, 56].include?(status.exitstatus)
        end
        unless status.success?
          stage = case status.exitstatus
          when 7, 28, 52, 56 then "连接失败或超时"
          when 35, 60 then "TLS 连接或证书验证失败"
          when 63 then "订阅内容超过大小限制"
          else "下载失败（curl #{status.exitstatus}）"
          end
          raise ArgumentError, "订阅下载失败（#{uri.hostname}）：#{stage}"
        end
        code, redirect = metadata.split("\n", 2)
        return File.binread(file.path, MAX_BYTES + 1).force_encoding(Encoding::UTF_8) if code == "200"
        raise ArgumentError, "订阅服务器（#{uri.hostname}）返回 HTTP #{code}" unless code.to_i.between?(300, 399) && redirect && !redirect.empty?
        url = redirect.strip
      end
    end
    raise ArgumentError, "订阅跳转次数过多"
  rescue URI::InvalidURIError, Resolv::ResolvError, Timeout::Error, IPAddr::InvalidAddressError
    raise ArgumentError, "订阅地址无法解析"
  end

  def public_addresses(host)
    # Pin DNS to the checked address so a second lookup cannot change the destination.
    raise ArgumentError, "订阅地址需要使用公开域名" unless host.match?(/\A[a-z0-9][a-z0-9.-]*\.[a-z][a-z0-9-]*\z/i)
    addresses = Timeout.timeout(5) { Resolv.getaddresses(host).map { |address| IPAddr.new(address) } }
    public_ips = addresses.reject { |address| NON_PUBLIC.any? { |range| range.family == address.family && range.include?(address) } }
    return public_ips.map(&:to_s).uniq unless public_ips.empty?
    reason = if addresses.empty?
      "DNS 未返回地址"
    elsif addresses.any? { |address| IPAddr.new("198.18.0.0/15").include?(address) }
      "DNS 返回了常用的 Fake-IP 网段，请检查该域名的 Fake-IP 过滤"
    else
      "DNS 仅返回受限地址"
    end
    raise ArgumentError, "订阅域名没有可用的公网 IP（#{host}）：#{reason}"
  rescue Resolv::ResolvError, Timeout::Error
    raise ArgumentError, "订阅域名 DNS 查询失败或超时（#{host}）"
  end
end
