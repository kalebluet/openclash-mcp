require_relative "manager"

manager = ConfigManager.new(__dir__)
importer = SubscriptionImport.new(manager)
nodes = %w[HK US SG JP KR TW].map do |region|
  {"name" => region, "type" => "socks5", "server" => "example.org", "port" => 1080}
end
preview = importer.prepare("template" => "@default", "source_yaml" => YAML.dump("proxies" => nodes))
config = YAML.safe_load(importer.export("ticket" => preview[:ticket])[:yaml], aliases: true)
rules = config.fetch("rules")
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
