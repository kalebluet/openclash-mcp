require_relative "manager"

manager = ConfigManager.new(__dir__)
importer = SubscriptionImport.new(manager)
nodes = %w[HK US SG JP KR TW].map do |region|
  {"name" => region, "type" => "socks5", "server" => "example.org", "port" => 1080}
end
preview = importer.prepare("template" => "@default", "source_yaml" => YAML.dump("proxies" => nodes))
config = YAML.safe_load(importer.export("ticket" => preview[:ticket])[:yaml], aliases: true)
rules = config.fetch("rules")
priority = %w[
  SRC-PORT,41641,DIRECT
  DST-PORT,41641,DIRECT
  DST-PORT,3478,DIRECT
  DOMAIN-SUFFIX,tailscale.com,DIRECT
  DOMAIN-SUFFIX,tailscale.io,DIRECT
  IP-CIDR,100.64.0.0/10,DIRECT,no-resolve
]
abort "Tailscale priority" unless rules.take(priority.size) == priority
priority.each do |rule|
  prefix = rule.split(",").take(2).join(",") + ","
  abort "Duplicate #{prefix}" unless rules.count { |entry| entry.start_with?(prefix) } == 1
end
boundary = rules.index("GEOSITE,cn,DIRECT")
{
  "主代理" => %w[gvt1.com redirector.gvt1.com play.google.com dl.google.com googlevideo.com android.clients.google.com live.com],
  "DIRECT" => %w[outlook.com outlook.live.com login.live.com outlook.cloud.microsoft outlook.office.com outlook.office365.com teams.microsoft.com weixin.qq.com dpfile.com],
  "AInet" => %w[copilot.microsoft.com gemini.google.com]
}.each do |target, hosts|
  hosts.each do |host|
    hit = manager.match_domain(rules, host)
    abort "#{host} #{hit}" unless hit[:target] == target && hit[:line] <= boundary
  end
end
dns = config.fetch("dns")
abort "Tailscale real IP" unless %w[+.tailscale.com +.tailscale.io].all? { |d| dns.fetch("fake-ip-filter").count(d) == 1 }
abort "DNS upstream" unless dns["nameserver"] == %w[https://dns.cloudflare.com/dns-query#DNS-Proxy https://dns.google/dns-query#DNS-Proxy] && !dns.key?("fallback")
%w[+.weixin.qq.com +.tencent.com +.dpfile.com geosite:cn,private].each do |key|
  abort key unless dns["nameserver-policy"].fetch(key) == %w[https://doh.pub/dns-query#DIRECT https://dns.alidns.com/dns-query#DIRECT]
end
groups = config.fetch("proxy-groups").to_h { |group| [group["name"], group] }
abort "DNS order" unless groups["DNS-Proxy"]["proxies"] == %w[主代理 故障转移]
%w[DNS-Proxy 故障转移].each do |name|
  group = groups.fetch(name)
  abort name unless group["type"] == "fallback" && group["interval"] == 300 && group["lazy"] == false
end
puts "OK #{rules.size} rules"

hbo = groups.fetch("HBO").fetch("proxies")
abort "HBO regions" unless (hbo & %w[JP KR 自动选择]).empty? && hbo.include?("US")
preview = importer.prepare("template" => "@default", "source_yaml" => YAML.dump("proxies" => nodes))
begin
  importer.export("ticket" => preview[:ticket], "assignments" => {"HBO" => ["JP"]})
  abort "HBO manual override"
rescue ArgumentError => e
  raise unless e.message.include?("HBO")
end
mixed = [{"name"=>"HBO","proxies"=>%w[HKnet US JP KR]}, {"name"=>"HKnet","proxies"=>%w[US JP]}]
importer.filter_hbo!(nodes, mixed)
abort "HBO nested" unless mixed.first["proxies"] == ["US"]
mixed.first["proxies"] = %w[JP KR]
importer.filter_hbo!(nodes, mixed)
abort "HBO empty" unless mixed.first["proxies"] == ["REJECT"]
puts "OK HBO"

test_nodes = nodes + [nodes.first.merge("name" => "US2")]
ticket = importer.prepare("template" => "@default", "source_yaml" => YAML.dump("proxies" => test_nodes))[:ticket]
manual = YAML.safe_load(importer.export("ticket" => ticket)[:yaml], aliases: true)
lookup = manual["proxy-groups"].to_h { |g| [g["name"], g] }
%w[AInet USnet 自动选择 日韩美自动选择].each do |name|
  outer = lookup.fetch(name)
  inner = lookup.fetch("#{name} · 自动")
  abort name unless outer["type"] == "select" && inner["type"] == "url-test" &&
    outer["proxies"] == [inner["name"]] + inner["proxies"] && inner["proxies"].include?("US2")
end
abort "single" unless lookup["HKnet"]["proxies"] == ["HK"]
abort "profile" unless manual.dig("profile","store-selected")
abort "repeat" unless manual == importer.selectable_config(manual)
puts "OK manual"

require_relative "router_deploy"
keys = %w[china_ip_route china_ip6_route]
[nil, "", "0", "1", "2"].repeated_permutation(2) do |pair|
  current = keys.zip(pair).to_h.merge("ipv6_enable" => "1")
  router = RouterDeploy.new(nil)
  router.define_singleton_method(:inspect_router) { |_host| {installed: true, core: true, settings: current} }
  plan = router.plan("test", YAML.dump(config))
  expected = keys.reject { |k| %w[0 2].include?(current[k]) }.map { |k| {key: k, from: current[k], to: "0"} }
  actual = plan[:settings_changes].select { |entry| keys.include?(entry[:key]) || entry[:key] == "ipv6_enable" }
  abort "Unexpected bypass change" unless actual == expected
  abort "Preserve changed settings" unless router.plan("test", YAML.dump(config), "preserve")[:settings_changes].empty?
end
puts "OK deployment profiles"
