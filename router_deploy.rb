require "shellwords"
require "timeout"

class RouterDeploy
  CONFIG_NAME = "/etc/openclash/config/agent-managed.yaml".freeze
  RELEASE_API = "https://api.github.com/repos/vernesong/OpenClash/releases/latest".freeze
  SETTINGS = %w[proxy_mode en_mode enable_redirect_dns enable_custom_dns enable_respect_rules
                enable_custom_clash_rules china_ip_route china_ip6_route ipv6_enable].freeze
  TOKEN = /\A[0-9a-f]{32}\z/
  PROBE = <<~'SH'.freeze
    set -eu
    test "$(id -u)" = 0
    test -r /etc/openwrt_release
    . /etc/openwrt_release
    if command -v apk >/dev/null; then pkg=apk
    elif command -v opkg >/dev/null; then pkg=opkg
    else exit 2; fi
    printf '%s\n' "${DISTRIB_ID:-OpenWrt}" "${DISTRIB_RELEASE:-unknown}" "${DISTRIB_ARCH:-unknown}" "$(uname -m)" "$pkg"
    if [ -x /etc/init.d/openclash ]; then echo present; else echo missing; fi
    if [ -x /etc/openclash/core/clash_meta ] || [ -x /tmp/etc/openclash/core/clash_meta ]; then echo present; else echo missing; fi
    for file in /etc/config/openclash /etc/config/firewall /etc/openclash/config/agent-managed.yaml; do
      if [ -f "$file" ]; then sha256sum "$file" | cut -d' ' -f1; else echo missing; fi
    done
    for key in proxy_mode en_mode enable_redirect_dns enable_custom_dns enable_respect_rules enable_custom_clash_rules china_ip_route china_ip6_route ipv6_enable; do
      value=$(uci -q get "openclash.config.$key" || :)
      printf '%s\n' "${value:-unset}"
    done
  SH

  def initialize(state, runner: nil, release: nil)
    @state = state
    @runner = runner || method(:ssh)
    @release = release || method(:latest_release)
    @plans = {}
  end

  def inspect_router(host)
    host = host.to_s
    unless host.match?(/\A[a-zA-Z0-9][a-zA-Z0-9._:-]{0,252}\z/)
      raise ArgumentError, "请输入路由器地址或本机 SSH 配置中的主机别名"
    end
    fields = @runner.call(host, PROBE, "", 20).lines.map(&:strip)
    unless fields.length == 10 + SETTINGS.size && %w[OpenWrt ImmortalWrt].any? { |id| fields[0].casecmp(id).zero? } && %w[apk opkg].include?(fields[4]) &&
           fields[7, 3].all? { |value| value.match?(/\A(?:missing|[0-9a-f]{64})\z/) }
      raise ArgumentError, "仅支持有管理员 SSH 权限的 OpenWrt / ImmortalWrt"
    end
    { system: fields[0], version: fields[1], package_arch: fields[2], machine: fields[3], package_manager: fields[4],
      installed: fields[5] == "present", core: fields[6] == "present", fingerprint: Digest::SHA256.hexdigest(fields.join("\n")),
      checksums: fields[7, 3], settings: SETTINGS.zip(fields.drop(10)).to_h }
  end

  def plan(host, yaml, profile = "yaml")
    router = inspect_router(host)
    settings, notes = setup_settings(router[:settings], yaml, profile)
    package = router[:installed] ? nil : @release.call(router[:package_manager])
    core = router[:core] ? nil : { "x86_64" => "linux-amd64-v1", "aarch64" => "linux-arm64" }[router[:machine]]
    raise ArgumentError, "此架构需要先手动安装 OpenClash Mihomo 内核" unless router[:core] || core
    expiry = Time.now.to_i + 600
    @plans.delete_if { |_, plan| plan[:expires] < Time.now.to_i }
    raise ArgumentError, "待部署计划过多" if @plans.size >= 10
    token = SecureRandom.hex(16)
    details = { plan_id: token, host: host, router: router.reject { |key, _| %i[fingerprint checksums].include?(key) },
                install_package: package&.fetch(:name), release: package&.fetch(:tag), install_core: core,
                target: CONFIG_NAME, expires: expiry, restarts_openclash: true, setup_profile: profile,
                settings_changes: settings.map { |key, value| { key: key, from: router[:settings][key], to: value } },
                notes: notes }
    @plans[token] = { host: host, yaml: yaml, router: router, package: package, core: core, settings: settings, expires: expiry }
    details
  end

  def apply(token, confirmed)
    writable!(confirmed)
    plan = @plans.delete(token)
    raise ArgumentError, "部署计划已失效，请重新预览" unless plan && plan[:expires] >= Time.now.to_i
    host = plan[:host]
    raise ArgumentError, "路由器状态已变化，请重新预览" unless inspect_router(host)[:fingerprint] == plan[:router][:fingerprint]
    package = plan[:package]
    if package
      bytes = fetch_https(package[:url], 30 * 1024 * 1024)
      raise ArgumentError, "OpenClash 安装包 SHA-256 校验失败" unless Digest::SHA256.hexdigest(bytes) == package[:digest]
    end
    pending = "/tmp/openclash-mcp-#{token}"
    backup = "/etc/openclash-mcp-backups/#{token}"
    save_receipt(token, host)
    @runner.call(host, "umask 077; mkdir #{pending}", "", 20)
    begin
      @runner.call(host, "umask 077; cat > #{pending}/payload.yaml", plan[:yaml], 30)
      if package
        @runner.call(host, "umask 077; cat > #{pending}/package.#{package[:ext]}", bytes, 60)
      end
      @runner.call(host, apply_script(plan, pending, backup), "", 240)
    rescue ArgumentError => failure
      message = begin
        @runner.call(host, restore_script(backup, idempotent: true), "", 90)
        "已恢复部署前的路由器配置（如果部署尚未开始，则无需恢复）"
      rescue ArgumentError
        "未能确认回滚，请检查路由器备份 #{backup}"
      end
      raise ArgumentError, "#{failure.message}。#{message}。回滚编号 #{token}"
    ensure
      @runner.call(host, "rm -f #{pending}/payload.yaml #{pending}/package.ipk #{pending}/package.apk; rmdir #{pending}", "", 12) rescue nil
    end
    { status: "verified", host: host, target: CONFIG_NAME, rollback_id: token, backup: backup }
  end

  def rollback(token, confirmed)
    writable!(confirmed)
    raise ArgumentError, "回滚编号无效" unless token.is_a?(String) && TOKEN.match?(token)
    receipt = JSON.parse(File.read(File.join(@state, "#{token}.json")))
    backup = "/etc/openclash-mcp-backups/#{token}"
    @runner.call(receipt.fetch("host"), restore_script(backup), "", 90)
    { status: "rolled_back", rollback_id: token, host: receipt["host"] }
  rescue Errno::ENOENT
    raise ArgumentError, "当前机器没有这个部署的回滚记录"
  end

  private

  def setup_settings(current, yaml, profile)
    raise ArgumentError, "设置模式可选 yaml 或 preserve" unless %w[yaml preserve].include?(profile)
    config = YAML.safe_load(yaml, permitted_classes: [Symbol], aliases: true)
    dns = config.fetch("dns", {})
    changes = {}
    notes = []
    if profile == "yaml"
      unless config.fetch("mode", "rule").to_s.downcase == "rule" && config["rules"].is_a?(Array)
        raise ArgumentError, "yaml 设置模式需要规则分流的模板；保留路由器现有设置请选 preserve"
      end
      changes["proxy_mode"] = "rule"
      %w[china_ip_route china_ip6_route].each do |key|
        next unless [nil, "", "0", "1"].include?(current[key])
        changes[key] = "0"
        next if current[key] == "0"
        family = key == "china_ip_route" ? "IPv4" : "IPv6"
        notes << "将关闭 #{family} 的大陆 IP 绕过，国内直连由 YAML 规则判断。"
      end
      if dns["enable"] != false && dns["enhanced-mode"] == "fake-ip"
        existing = current["en_mode"]
        changes["en_mode"] = case existing
        when "fake-ip-tun", "redir-host-tun" then "fake-ip-tun"
        when "fake-ip-mix", "redir-host-mix" then "fake-ip-mix"
        else "fake-ip"
        end
        changes["enable_redirect_dns"] = current["enable_redirect_dns"] == "2" ? "2" : "1"
        changes["enable_custom_dns"] = "0"
        changes["enable_respect_rules"] = dns["respect-rules"] == true ? "1" : "0"
      else
        notes << "模板未启用 Fake-IP，保留路由器现有 DNS 和运行模式。"
      end
    end
    notes << "路由器已启用自定义分流规则，实际匹配顺序可能与 YAML 不同。" if current["enable_custom_clash_rules"] == "1"
    if %w[china_ip_route china_ip6_route].any? { |key| %w[1 2].include?(changes.fetch(key, current[key])) }
      notes << "将保留已启用的区域 IP 绕过或回国模式，部分流量可能在进入内核前已被分流。"
    end
    if current["ipv6_enable"] == "1"
      notes << "当前路由器接管 IPv6，部署后需单独检查 IPv6 分流。"
    end
    [changes.reject { |key, value| current[key] == value }, notes]
  rescue Psych::Exception
    raise ArgumentError, "不能解析调试用 YAML，请重新导出"
  end

  def writable!(confirmed)
    unless ENV["OPENCLASH_MCP_ALLOW_WRITE"] == "1" && confirmed == true
      raise ArgumentError, "写入需要用户确认，并在本地 MCP 启动配置中启用 OPENCLASH_MCP_ALLOW_WRITE=1"
    end
  end

  def save_receipt(token, host)
    FileUtils.mkdir_p(@state, mode: 0o700)
    File.open(File.join(@state, "#{token}.json"), File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
      file.write(JSON.generate(host: host))
    end
  end

  def latest_release(manager)
    ext = manager == "apk" ? "apk" : "ipk"
    release = JSON.parse(fetch_https(RELEASE_API, 2 * 1024 * 1024))
    assets = Array(release["assets"]).select do |asset|
      asset["name"].to_s.match?(/\Aluci-app-openclash[_-][A-Za-z0-9_.-]+\.#{ext}\z/)
    end
    asset = assets.size == 1 ? assets.first : nil
    match = asset && /\Asha256:([0-9a-f]{64})\z/.match(asset["digest"].to_s)
    url = asset && asset["browser_download_url"]
    unless match && url.to_s.match?(%r{\Ahttps://github\.com/vernesong/OpenClash/releases/download/[^\s]+\z}i)
      raise ArgumentError, "官方发布中没有唯一且可校验的 OpenClash .#{ext} 安装包"
    end
    { ext: ext, tag: release["tag_name"], name: asset["name"], url: url, digest: match[1] }
  rescue JSON::ParserError
    raise ArgumentError, "无法读取 OpenClash 官方发布信息"
  end

  def fetch_https(url, limit)
    output = process(
      ["/usr/bin/curl", "-q", "--silent", "--fail", "--location", "--proto", "=https", "--proto-redir", "=https",
       "--connect-timeout", "8", "--max-time", "75", "--max-filesize", limit.to_s,
       "--user-agent", "OpenClash-MCP", url], "", 80, "无法下载 OpenClash 官方文件"
    )
    raise ArgumentError, "OpenClash 下载文件过大" if output.bytesize > limit
    output
  end

  def ssh(host, script, data, timeout)
    command = ["/usr/bin/ssh", "-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
               "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=8", "-o", "ServerAliveCountMax=2",
               "-l", "root", "--", host, "sh -c #{Shellwords.escape(script)}"]
    process(command, data, timeout, "路由器操作失败，请检查 SSH 密钥、主机指纹、OpenClash 状态或系统日志")
  end

  def process(command, data, seconds, error)
    Tempfile.create("mcp-input") do |input|
      Tempfile.create("mcp-output") do |output|
        input.binmode
        input.write(data)
        input.rewind
        pid = Process.spawn(*command, in: input, out: output, err: File::NULL, pgroup: true)
        begin
          _, status = Timeout.timeout(seconds) { Process.wait2(pid) }
        rescue Timeout::Error
          Process.kill("KILL", -pid) rescue nil
          Process.wait(pid) rescue nil
          raise ArgumentError, "#{error}（超时）"
        end
        raise ArgumentError, error unless status.success?
        output.rewind
        output.binmode
        output.read
      end
    end
  end

  def apply_script(plan, pending, backup)
    router = plan.fetch(:router)
    install = case router[:package_manager]
              when "apk" then "apk add --allow-untrusted #{pending}/package.apk"
              else "opkg update && opkg install #{pending}/package.ipk"
              end
    core = plan[:core]
    <<~SH
      set -eu
      umask 077
      mkdir /tmp/openclash-mcp.lock
      trap 'rmdir /tmp/openclash-mcp.lock' EXIT
      test -r #{pending}/payload.yaml
      check() {
        if [ -f "$1" ]; then current=$(sha256sum "$1" | cut -d' ' -f1); else current=missing; fi
        test "$current" = "$2"
      }
      check /etc/config/openclash #{router[:checksums][0]}
      check /etc/config/firewall #{router[:checksums][1]}
      check #{CONFIG_NAME} #{router[:checksums][2]}
      mkdir -p /etc/openclash-mcp-backups
      mkdir #{backup}
      for name in openclash firewall dhcp ucitrack; do
        if [ -f "/etc/config/$name" ]; then cp -p "/etc/config/$name" "#{backup}/$name"; fi
      done
      if [ -f #{CONFIG_NAME} ]; then cp -p #{CONFIG_NAME} #{backup}/managed.yaml; fi
      if [ -f /etc/openclash-mcp-backups/current ]; then cp /etc/openclash-mcp-backups/current #{backup}/previous; fi
      if [ -x /etc/init.d/openclash ]; then touch #{backup}/installed; fi
      if /etc/init.d/openclash enabled 2>/dev/null; then touch #{backup}/boot; fi
      if pidof clash clash_meta mihomo >/dev/null 2>&1; then touch #{backup}/running; fi
      touch #{backup}/complete
      #{install if plan[:package]}
      test -x /etc/init.d/openclash
      #{core ? "uci set openclash.config.core_version=#{core}\nuci commit openclash\nbash /usr/share/openclash/openclash_core.sh Meta 0" : ""}
      binary=/etc/openclash/core/clash_meta
      if [ ! -x "$binary" ]; then binary=/tmp/etc/openclash/core/clash_meta; fi
      test -x "$binary"
      "$binary" -t -d /etc/openclash -f #{pending}/payload.yaml
      mkdir -p /etc/openclash/config
      cp #{pending}/payload.yaml #{CONFIG_NAME}.new
      mv -f #{CONFIG_NAME}.new #{CONFIG_NAME}
      uci set openclash.config.config_path=#{CONFIG_NAME}
      uci set openclash.config.enable=1
      #{plan.fetch(:settings).map { |key, value| "uci set #{Shellwords.escape("openclash.config.#{key}=#{value}")}" }.join("\n")}
      uci commit openclash
      /etc/init.d/openclash enable
      /etc/init.d/openclash restart
      for i in $(seq 1 20); do
        if pidof clash clash_meta mihomo >/dev/null 2>&1 && [ "$(uci -q get openclash.config.enable)" = 1 ] && [ "$(uci -q get openclash.config.config_path)" = #{CONFIG_NAME} ]; then
          #{plan.fetch(:settings).map { |key, value| "test \"$(uci -q get openclash.config.#{key})\" = #{Shellwords.escape(value)}" }.join("\n")}
          printf '%s\n' #{File.basename(backup)} > /etc/openclash-mcp-backups/current
          exit 0
        fi
        sleep 2
      done
      exit 1
    SH
  end

  def restore_script(backup, idempotent: false)
    <<~SH
      set -eu
      #{idempotent ? "test -f #{backup}/complete || exit 0" : "test -f #{backup}/complete"}
      mkdir /tmp/openclash-mcp.lock
      trap 'rmdir /tmp/openclash-mcp.lock' EXIT
      #{idempotent ? "" : "test \"$(cat /etc/openclash-mcp-backups/current)\" = #{File.basename(backup)}"}
      if [ -x /etc/init.d/openclash ]; then /etc/init.d/openclash stop; fi
      if [ ! -f #{backup}/installed ] && [ -x /etc/init.d/openclash ]; then
        /etc/init.d/openclash disable
        if command -v apk >/dev/null; then apk del luci-app-openclash; else opkg remove luci-app-openclash; fi
      fi
      for name in openclash firewall dhcp ucitrack; do
        if [ -f "#{backup}/$name" ]; then cp -p "#{backup}/$name" "/etc/config/$name"
        else rm -f "/etc/config/$name"; fi
      done
      if [ -f #{backup}/managed.yaml ]; then cp -p #{backup}/managed.yaml #{CONFIG_NAME}
      else rm -f #{CONFIG_NAME}; fi
      rm -f #{CONFIG_NAME}.new
      /etc/init.d/firewall reload
      if [ -f #{backup}/installed ]; then
        if [ -f #{backup}/boot ]; then /etc/init.d/openclash enable; else /etc/init.d/openclash disable; fi
        if [ -f #{backup}/running ]; then /etc/init.d/openclash start; fi
      fi
      if [ -f #{backup}/previous ]; then cp #{backup}/previous /etc/openclash-mcp-backups/current
      else rm -f /etc/openclash-mcp-backups/current; fi
    SH
  end
end
