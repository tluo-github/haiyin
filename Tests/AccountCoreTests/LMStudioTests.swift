import XCTest
@testable import AccountCore

final class LMStudioTests: XCTestCase {
  func testNormalizeAndValidateLocalURL() {
    XCTAssertEqual(LMStudioConfig.normalizedBaseURL(""), "http://127.0.0.1:1234")
    XCTAssertEqual(LMStudioConfig.normalizedBaseURL("http://127.0.0.1:1234/"), "http://127.0.0.1:1234")
    XCTAssertEqual(LMStudioConfig.normalizedBaseURL("http://127.0.0.1:1234/v1/"), "http://127.0.0.1:1234")
    XCTAssertTrue(LMStudioConfig.isValidLocalURL("http://127.0.0.1:1234"))
    XCTAssertTrue(LMStudioConfig.isValidLocalURL("http://localhost:1235"))
    XCTAssertTrue(LMStudioConfig.isValidLocalURL("http://[::1]:1234"))
    XCTAssertFalse(LMStudioConfig.isValidLocalURL("https://api.openai.com"))
    XCTAssertFalse(LMStudioConfig.isValidLocalURL("http://192.168.1.10:1234"))
  }

  func testModelPrefixParsingAndFormatting() {
    XCTAssertEqual(LMStudioConfig.parseModelID("lmstudio:qwen4-35b-a3b"), "qwen4-35b-a3b")
    XCTAssertEqual(LMStudioConfig.parseModelID("LMSTUDIO: qwen4-35b-a3b "), "qwen4-35b-a3b")
    XCTAssertNil(LMStudioConfig.parseModelID("gpt-5.4"))
    XCTAssertNil(LMStudioConfig.parseModelID("lmstudio:"))
    XCTAssertEqual(LMStudioConfig.prefixedModel("qwen4-35b-a3b"), "lmstudio:qwen4-35b-a3b")
    XCTAssertEqual(LMStudioConfig.prefixedModel("lmstudio:qwen4-35b-a3b"), "lmstudio:qwen4-35b-a3b")
  }

  func testOpenCodeLMStudioConfigJSON() throws {
    let json = try ModelRunner.lmStudioConfigJSON(
      baseURL: "http://127.0.0.1:1235/v1",
      model: "qwen/qwen4-35b-a3b",
      context: 65536
    )
    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    XCTAssertEqual(obj["enabled_providers"] as? [String], ["lmstudio"])
    let provider = try XCTUnwrap((obj["provider"] as? [String: Any])?["lmstudio"] as? [String: Any])
    XCTAssertEqual(provider["npm"] as? String, "@ai-sdk/openai-compatible")
    XCTAssertEqual((provider["options"] as? [String: Any])?["baseURL"] as? String, "http://127.0.0.1:1235/v1")
    let model = try XCTUnwrap((provider["models"] as? [String: Any])?["qwen/qwen4-35b-a3b"] as? [String: Any])
    let limit = try XCTUnwrap(model["limit"] as? [String: Int])
    XCTAssertEqual(limit["context"], 65536)
    XCTAssertEqual(limit["output"], 8192)

    XCTAssertThrowsError(try ModelRunner.lmStudioConfigJSON(
      baseURL: "https://example.com",
      model: "qwen/qwen4-35b-a3b",
      context: 32768
    ))
    XCTAssertTrue(ModelRunner.validModel("deepseek/deepseek-v4-pro"))
    XCTAssertFalse(ModelRunner.validModel("deepseek-v4-pro"))
    XCTAssertFalse(ModelRunner.validModel("deepseek/-bad"))
  }

  func testParseModelsJSON() throws {
    let raw = """
    {
      "data": [
        {"id": "qwen4-35b-a3b"},
        {"id": "llama-3.3-70b"},
        {"id": "qwen4-35b-a3b"},
        {"id": "  "}
      ]
    }
    """
    let models = try LMStudioClient.parseModelsJSON(Data(raw.utf8))
    XCTAssertEqual(models, ["llama-3.3-70b", "qwen4-35b-a3b"])
  }

  func testNativeLoadedContexts() throws {
    let data = Data("""
    {"models":[
      {"type":"llm","key":"qwen/qwen4-35b-a3b","max_context_length":1048576,
       "loaded_instances":[{"config":{"context_length":65536}}]},
      {"type":"embedding","key":"nomic"},
      {"type":"llm","key":"qwen-DFlash2"},
      {"type":"llm","key":"idle","loaded_instances":[]},
      {"type":"llm","key":"unknown","loaded_instances":[{}]},
      {"type":"llm","key":"multi","loaded_instances":[{"config":{"context_length":16384}},{"config":{"context_length":12000}}]}
    ]}
    """.utf8)
    let probe = try LMStudioClient.parseProbe(data)
    XCTAssertEqual(probe.models, ["idle", "multi", "qwen/qwen4-35b-a3b", "unknown"])
    XCTAssertEqual(probe.loadStatus(for: "qwen/qwen4-35b-a3b"), "已加载 · 64K")
    XCTAssertEqual(probe.loadStatus(for: "idle"), "未加载")
    XCTAssertNil(probe.contextLength(for: "idle"))
    XCTAssertNil(probe.contextLength(for: "unknown"))
    XCTAssertEqual(probe.contextLength(for: "multi"), 12000)
  }

  func testLegacyChatOnly() throws {
    let probe = try LMStudioClient.parseProbe(Data("""
    {"data":[{"id":"qwen/qwen4-35b-a3b"},{"id":"qwen4-35b-a3b-dflash2"},
      {"id":"text-embedding-nomic-embed-text-v1.5"},{"id":"QWEN-DRAFT"},{"id":"drafting"}]}
    """.utf8))
    XCTAssertEqual(probe.models, ["drafting", "qwen/qwen4-35b-a3b"])
    XCTAssertNil(probe.loadStatus(for: "qwen/qwen4-35b-a3b"))
  }

  func testDottedWorkspace() {
    let value = WorkspaceTrust.codexTrustConfigValue(for: "/private/tmp/test.v2")
    XCTAssertEqual(value, #"projects={"/private/tmp/test.v2"={trust_level="trusted"}}"#)
  }

  func testAccountConfigBackwardCompatibleDecode() throws {
    let legacy = Data("{\"proxy\":\"http://127.0.0.1:7890\"}".utf8)
    let decoded = try JSONDecoder().decode(AccountConfig.self, from: legacy)
    XCTAssertEqual(decoded.proxy, "http://127.0.0.1:7890")
    XCTAssertEqual(decoded.lmStudio, LMStudioConfig())
    XCTAssertEqual(decoded.lmStudio.preferredContextLength, 32768)
    XCTAssertTrue(decoded.customAPIProviders.isEmpty)
    XCTAssertEqual(LMStudioConfig.port(from: "http://127.0.0.1:1234"), 1234)
    XCTAssertEqual(LMStudioConfig.port(from: "http://127.0.0.1:1235/v1"), 1235)
    XCTAssertEqual(LMStudioConfig.port(from: "http://localhost"), 1234)
  }

  func testCustomAPIProviderAndInjection() throws {
    XCTAssertTrue(CustomAPIProvider.isValidBaseURL("https://dashscope.aliyuncs.com/compatible-mode/v1"))
    XCTAssertFalse(CustomAPIProvider.isValidBaseURL("ftp://example.com"))
    XCTAssertEqual(
      CustomAPIProvider.parseModelList("qwen-max, deepseek-v3，qwen-max\n -bad \n glm-4.5"),
      ["qwen-max", "deepseek-v3", "glm-4.5"]
    )
    XCTAssertEqual(CustomAPIProvider.makeID(from: "DeepSeek", existing: []), "custom-deepseek")
    XCTAssertEqual(CustomAPIProvider.makeID(from: "阿里百炼", existing: ["custom"]), "custom-2")
    XCTAssertEqual(CustomAPIProvider.defaultPresets.map(\.id), ["qwen", "zhipu", "volcengine"])
    XCTAssertTrue(CustomAPIProvider.defaultPresets.allSatisfy { CustomAPIProvider.isValidBaseURL($0.baseURL) && !$0.models.isEmpty })

    let provider = CustomAPIProvider(
      id: "aliyun",
      name: "阿里百炼",
      baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1/",
      models: ["qwen-max", "qwen3-coder-plus"]
    )
    let json = try ModelRunner.customProvidersConfigJSON([(provider, "sk-demo-key")])
    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    XCTAssertNil(obj["enabled_providers"])
    let entry = try XCTUnwrap((obj["provider"] as? [String: Any])?["aliyun"] as? [String: Any])
    let opts = try XCTUnwrap(entry["options"] as? [String: Any])
    XCTAssertEqual(opts["baseURL"] as? String, "https://dashscope.aliyuncs.com/compatible-mode/v1")
    XCTAssertEqual(opts["apiKey"] as? String, "sk-demo-key")
    let models = try XCTUnwrap(entry["models"] as? [String: Any])
    XCTAssertEqual(Set(models.keys), Set(["qwen-max", "qwen3-coder-plus"]))

    // 验证环境变量优先，不覆盖终端已显式配置的 Key
    let deepseek = try XCTUnwrap(BuiltinAPIProvider.find("deepseek"))
    var envWithExisting = ["DEEPSEEK_API_KEY": "sk-from-terminal"]
    ModelRunner.injectBuiltinKey(for: deepseek, into: &envWithExisting) { _ in "sk-from-keychain" }
    XCTAssertEqual(envWithExisting["DEEPSEEK_API_KEY"], "sk-from-terminal")

    var envEmpty: [String: String] = [:]
    ModelRunner.injectBuiltinKey(for: deepseek, into: &envEmpty) { _ in "sk-from-keychain" }
    XCTAssertEqual(envEmpty["DEEPSEEK_API_KEY"], "sk-from-keychain")
  }

  func testToolInstallerPlansAndProxy() {
    let bare = ToolInstallEnvironment(hasBrew: false, hasNpm: false, proxy: "")
    let claudeBare = ToolInstaller.plan(for: .claude, env: bare)
    XCTAssertTrue(claudeBare.canInstallDirectly)
    XCTAssertEqual(claudeBare.displayCommand, "curl -fsSL https://claude.ai/install.sh | bash")

    let opencodeBare = ToolInstaller.plan(for: .opencode, env: bare)
    XCTAssertTrue(opencodeBare.canInstallDirectly)
    XCTAssertEqual(opencodeBare.displayCommand, "curl -fsSL https://opencode.ai/install | bash")

    let codexBare = ToolInstaller.plan(for: .codex, env: bare)
    XCTAssertFalse(codexBare.canInstallDirectly)
    XCTAssertNotNil(codexBare.prerequisiteCommand)

    let agyBare = ToolInstaller.plan(for: .agy, env: bare)
    XCTAssertFalse(agyBare.canInstallDirectly)
    XCTAssertNotNil(agyBare.prerequisiteCommand)

    let fullWithProxy = ToolInstallEnvironment(hasBrew: true, hasNpm: true, proxy: "http://127.0.0.1:7890")
    let opencodeBrew = ToolInstaller.plan(for: .opencode, env: fullWithProxy)
    XCTAssertEqual(opencodeBrew.displayCommand, "brew install anomalyco/tap/opencode-v2")
    XCTAssertTrue(opencodeBrew.terminalCommand.hasPrefix("export HTTP_PROXY='http://127.0.0.1:7890'"))
    XCTAssertTrue(opencodeBrew.terminalCommand.hasSuffix("&& brew install anomalyco/tap/opencode-v2"))

    let codexNpm = ToolInstaller.plan(for: .codex, env: fullWithProxy)
    XCTAssertTrue(codexNpm.canInstallDirectly)
    XCTAssertEqual(codexNpm.displayCommand, "npm install -g @openai/codex")

    let brewOnly = ToolInstallEnvironment(hasBrew: true, hasNpm: false, proxy: "")
    XCTAssertEqual(ToolInstaller.plan(for: .codex, env: brewOnly).displayCommand, "brew install --cask codex")
    XCTAssertTrue(ToolInstaller.plan(for: .agy, env: brewOnly).canInstallDirectly)
  }
}
