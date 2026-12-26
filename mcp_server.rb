require_relative "manager"
require_relative "router_deploy"

class OpenClashMCP
  VERSIONS = %w[2024-11-05 2025-03-26 2025-06-18 2025-11-25].freeze
  INFO = { name: "openclash-config-manager", version: "0.4.2" }.freeze
  STRING = { type: "string", minLength: 1 }.freeze
  CONFIRM = { type: "boolean", const: true }.freeze
  MAPPING = { type: "object", additionalProperties: { type: "array", items: STRING } }.freeze
  TOOL_SPECS = {
    "inspect_router" => ["Inspect an authorized OpenWrt/ImmortalWrt router over SSH.", { host: STRING }, %w[host], true],
    "preview_subscription" => ["Read a Clash/Mihomo HTTPS subscription or a local YAML file and preview node groups using the universal template. Provide exactly one of url or yaml_path.",
                               { url: STRING, yaml_path: STRING }, [], true],
    "generate_yaml" => ["Export a previously previewed subscription to a private local YAML file.",
                        { ticket: STRING, assignments: MAPPING }, %w[ticket], false],
    "plan_deploy" => ["Inspect the router and plan OpenClash installation or configuration. The default yaml profile disables mainland IP bypass for IPv4 and IPv6. Use preserve to retain plugin settings. No router writes.",
                      { host: STRING, yaml_id: STRING, setup_profile: { type: "string", enum: %w[yaml preserve] } }, %w[host yaml_id], true],
    "apply_deploy" => ["Install or activate the planned OpenClash configuration. Ask the user to confirm first.",
                       { plan_id: STRING, confirm: CONFIRM }, %w[plan_id confirm], false],
    "rollback_deploy" => ["Restore the router configuration saved by a deployment. Ask the user to confirm first.",
                          { rollback_id: STRING, confirm: CONFIRM }, %w[rollback_id confirm], false]
  }.freeze

  def initialize(state:, subscriptions: nil, router: nil)
    @state = state
    @subscriptions = subscriptions || SubscriptionImport.new(ConfigManager.new(__dir__, only: "default-template.yaml"))
    @router = router || RouterDeploy.new(File.join(state, "deployments"))
  end

  def run
    $stdout.sync = true
    while (line = $stdin.gets(1_048_577))
      break if line.bytesize > 1_048_576
      response = route_line(line)
      puts JSON.generate(response) if response
    end
  end

  def route_line(line)
    request = JSON.parse(line)
    unless request.is_a?(Hash) && request["jsonrpc"] == "2.0" && request["method"].is_a?(String)
      return error(nil, -32600, "Invalid Request")
    end
    return nil unless request.key?("id")
    id = request["id"]
    params = request.fetch("params", {})
    return error(id, -32602, "Invalid params") unless params.is_a?(Hash)
    result = case request["method"]
             when "initialize"
               requested = params["protocolVersion"]
               version = VERSIONS.include?(requested) ? requested : VERSIONS.last
               { protocolVersion: version, serverInfo: INFO, capabilities: { tools: {} } }
             when "ping" then {}
             when "tools/list" then { tools: tools }
             when "tools/call" then tool_call(params)
             else return error(id, -32601, "Method not found")
             end
    { jsonrpc: "2.0", id: id, result: result }
  rescue JSON::ParserError
    error(nil, -32700, "Parse error")
  rescue ArgumentError
    error(id, -32602, "Invalid params")
  end

  private

  def error(id, code, message)
    { jsonrpc: "2.0", id: id, error: { code: code, message: message } }
  end

  def tools
    TOOL_SPECS.map do |name, (description, properties, required, readonly)|
      { name: name, description: description, inputSchema: { type: "object", properties: properties,
        required: required, additionalProperties: false }, annotations: { readOnlyHint: readonly } }
    end
  end

  def tool_call(params)
    name = params["name"]
    arguments = params.fetch("arguments", {})
    spec = TOOL_SPECS[name]
    raise ArgumentError, "Unknown tool" unless spec
    _, properties, required, = spec
    unless arguments.is_a?(Hash) && (required - arguments.keys).empty? &&
           (arguments.keys - properties.keys.map(&:to_s)).empty? &&
           arguments.all? { |key, value| valid_argument?(properties.fetch(key.to_sym), value) }
      raise ArgumentError, "工具参数无效"
    end
    result = case name
             when "inspect_router" then @router.inspect_router(arguments.fetch("host"))
             when "preview_subscription" then preview_subscription(arguments)
             when "generate_yaml" then save_yaml(@subscriptions.export(arguments))
             when "plan_deploy" then @router.plan(arguments.fetch("host"), read_yaml(arguments.fetch("yaml_id")), arguments.fetch("setup_profile", "yaml"))
             when "apply_deploy" then @router.apply(arguments.fetch("plan_id"), arguments.fetch("confirm"))
             when "rollback_deploy" then @router.rollback(arguments.fetch("rollback_id"), arguments.fetch("confirm"))
             end
    { content: [{ type: "text", text: JSON.generate(result) }] }
  rescue ArgumentError, KeyError => failure
    { isError: true, content: [{ type: "text", text: failure.message }] }
  rescue StandardError => failure
    warn failure.class
    { isError: true, content: [{ type: "text", text: "操作失败，请检查本地权限和运行环境" }] }
  end

  def valid_argument?(schema, value)
    case schema[:type]
    when "string" then value.is_a?(String) && !value.empty? && (!schema[:enum] || schema[:enum].include?(value))
    when "boolean" then value == true
    when "object" then value.is_a?(Hash) && value.values.all? { |items| items.is_a?(Array) && items.all? { |item| item.is_a?(String) && !item.empty? } }
    end
  end

  def preview_subscription(arguments)
    unless arguments.key?("url") ^ arguments.key?("yaml_path")
      raise ArgumentError, "请提供订阅地址 url 或本地 YAML 路径 yaml_path，二选一"
    end
    source = { "template" => SubscriptionImport::DEFAULT_TEMPLATE }
    if arguments.key?("url")
      source["url"] = arguments.fetch("url")
    else
      path = File.expand_path(arguments.fetch("yaml_path"))
      unless %w[.yaml .yml].include?(File.extname(path).downcase) && File.file?(path)
        raise ArgumentError, "本地 YAML 文件不存在或扩展名不正确"
      end
      source["source_yaml"] = File.binread(path, SubscriptionImport::MAX_BYTES + 1).force_encoding(Encoding::UTF_8)
    end
    @subscriptions.prepare(source)
  rescue SystemCallError
    raise ArgumentError, "无法读取指定的本地 YAML"
  end

  def save_yaml(exported)
    id = SecureRandom.hex(16)
    directory = File.join(@state, "exports")
    FileUtils.mkdir_p(directory, mode: 0o700)
    path = File.join(directory, "#{id}.yaml")
    File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(exported.fetch(:yaml)) }
    { yaml_id: id, local_path: path, suggested_filename: exported.fetch(:filename) }
  end

  def read_yaml(id)
    raise ArgumentError, "配置编号无效" unless RouterDeploy::TOKEN.match?(id)
    File.binread(File.join(@state, "exports", "#{id}.yaml"))
  rescue Errno::ENOENT
    raise ArgumentError, "找不到本地导出的 YAML，请重新生成"
  end
end

if $PROGRAM_NAME == __FILE__
  state = File.expand_path(ENV.fetch("OPENCLASH_MCP_STATE", "~/.openclash-mcp"))
  OpenClashMCP.new(state: state).run
end
