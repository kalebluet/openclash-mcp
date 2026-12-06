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
    url = request.fetch("url")
    raise ArgumentError, "请输入 HTTPS 订阅地址" unless url.is_a?(String) && !url.empty?
    nodes = parse(@fetcher.call(url.strip))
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
      if slot && candidates.empty? && !%w[AInet SGnet].include?(name) && group_names.include?("自动选择")
        candidates = name == "自动选择" ? names : ["自动选择"]
      end
      { name: name, missing: slot ? [] : missing, dropped: missing, candidates: candidates, retained: members - missing,
        allow_auto: slot && name != "自动选择" && group_names.include?("自动选择") }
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
      unless picked.is_a?(Array) && !picked.empty? && (picked - allowed).empty?
        raise ArgumentError, "请为「#{group['name']}」选择至少一个新节点"
      end
      old = group.fetch("proxies")
      first = old.index(affected[:dropped].first)
      group.merge("proxies" => (old.take(first) + picked + old.drop(first).reject { |name| affected[:dropped].include?(name) }).uniq)
    end
    known = names + groups.map { |group| group.fetch("name") } + BUILTINS
    nodes.each do |node|
      dialer = node["dialer-proxy"]
      raise ArgumentError, "节点「#{node['name']}」引用了未知的拨号代理" if dialer && !known.include?(dialer)
    end
    updated = template[:data].merge("proxies" => nodes, "proxy-groups" => groups)
    yaml = YAML.dump(updated)
    unless YAML.safe_load(yaml, permitted_classes: [Symbol], aliases: true) == updated
      raise ArgumentError, "生成结果未通过 YAML 校验"
    end
    filename = pending[:template] == DEFAULT_TEMPLATE ? "通用分流" : File.basename(pending[:template], File.extname(pending[:template]))
    { filename: "#{filename}-订阅更新.yaml", yaml: yaml }
  end

  private

  def read_template(name)
    return @manager.read(name) unless name == DEFAULT_TEMPLATE
    raw = File.read(File.join(__dir__, "default-template.yaml"))
    data = YAML.safe_load(raw, permitted_classes: [Symbol], aliases: true)
    { raw: raw, data: data, groups: data.fetch("proxy-groups").map { |group| group.fetch("name") } }
  end

  def suggest(names, region)
    return names if region == "ALL"
    return names.reject { |name| REGION_NAMES.values.any? { |pattern| pattern.match?(name) } } if region == "OTHER"
    return names.select { |name| %w[JP KR US].any? { |key| REGION_NAMES.fetch(key).match?(name) } } if region == "JP-KR-US"
    names.select { |name| REGION_NAMES.fetch(region).match?(name) }
  end

  def validate_template(source)
    data = source.fetch(:data)
    raise ArgumentError, "此入口需要模板使用内联 proxies" unless data["proxies"].is_a?(Array) && data["proxy-providers"].to_h.empty?
    raise ArgumentError, "此模板没有可用代理组" if source[:groups].empty?
  end

  def parse(body)
    raise ArgumentError, "订阅内容过大" if body.bytesize > MAX_BYTES
    data = YAML.safe_load(body, aliases: false)
    nodes = data["proxies"] if data.is_a?(Hash)
    unless nodes.is_a?(Array) && nodes.size.between?(1, 4000) && nodes.all? { |node| valid_node?(node) }
      raise ArgumentError, "需要包含内联 proxies 的 Clash / Mihomo YAML 订阅"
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
      address = public_address(uri.hostname)
      Tempfile.create("subscription") do |file|
        mapping = "#{uri.hostname}:#{uri.port}:#{address.include?(':') ? "[#{address}]" : address}"
        settings = "url = #{JSON.generate(url)}\n"
        metadata, _, status = Open3.capture3(
          "/usr/bin/curl", "-q", "--config", "-", "--silent", "--proto", "=https", "--noproxy", "*",
          "--resolve", mapping, "--connect-timeout", "5", "--max-time", "12", "--max-filesize", MAX_BYTES.to_s,
          "--user-agent", "Clash.Meta", "--output", file.path, "--write-out", "%{http_code}\n%{redirect_url}",
          stdin_data: settings
        )
        raise ArgumentError, "订阅下载失败，请检查地址及网络连接" unless status.success?
        code, redirect = metadata.split("\n", 2)
        return File.binread(file.path, MAX_BYTES + 1).force_encoding(Encoding::UTF_8) if code == "200"
        raise ArgumentError, "订阅服务器返回 HTTP #{code}" unless code.to_i.between?(300, 399) && redirect && !redirect.empty?
        url = redirect.strip
      end
    end
    raise ArgumentError, "订阅跳转次数过多"
  rescue URI::InvalidURIError, Resolv::ResolvError, Timeout::Error, IPAddr::InvalidAddressError
    raise ArgumentError, "订阅地址无法解析"
  end

  def public_address(host)
    # Pin DNS to the checked address so a second lookup cannot change the destination.
    raise ArgumentError, "订阅地址需要使用公开域名" unless host.match?(/\A[a-z0-9][a-z0-9.-]*\.[a-z][a-z0-9-]*\z/i)
    addresses = Timeout.timeout(5) { Resolv.getaddresses(host).map { |address| IPAddr.new(address) } }
    public_ip = addresses.find { |address| NON_PUBLIC.none? { |range| range.include?(address) } }
    raise ArgumentError, "订阅地址没有可用的公网 IP" unless public_ip
    public_ip.to_s
  end
end
