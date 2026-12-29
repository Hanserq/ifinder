import Foundation
import Testing

@testable import iFinder

extension AISuite.AIChatTests {
    // MARK: Installed CLI arguments

    @Test func grokArgumentsPassModelPromptFileAndOmitEffortWhenUnset() {
        let workspace = URL(filePath: "/tmp/ifinder-ws", directoryHint: .isDirectory)
        let promptFile = workspace.appending(path: "ifinder-prompt-1.txt")
        let args = InstalledCLIProvider.arguments(
            kind: .grok, model: "grok-4.7-build-fast", effort: nil, workspace: workspace,
            promptFile: promptFile)
        #expect(Self.flagValue("--prompt-file", in: args) == promptFile.path)
        #expect(Self.flagValue("--model", in: args) == "grok-4.7-build-fast")
        #expect(Self.flagValue("--output-format", in: args) == "streaming-messages-json")
        #expect(args.contains("--include-partial-messages"))
        #expect(Self.flagValue("--max-turns", in: args) == "1")
        #expect(Self.flagValue("--tools", in: args) == "")
        #expect(Self.flagValue("--deny", in: args) == "*")
        #expect(Self.flagValue("--sandbox", in: args) == "workspace")
        #expect(args.contains("--verbatim"))
        #expect(Self.flagValue("--cwd", in: args) == workspace.path)
        #expect(Self.flagValue("--rules", in: args) == InstalledCLIProvider.safetyInstructions)
        #expect(!args.contains("--effort"))

        let withEffort = InstalledCLIProvider.arguments(
            kind: .grok, model: "grok-4.7", effort: "low", workspace: workspace,
            promptFile: promptFile)
        #expect(Self.flagValue("--effort", in: withEffort) == "low")
    }

    @Test func claudeOpenCodeCursorAndCodexArgumentsCarrySelectedModelAndEffort() {
        let workspace = URL(filePath: "/tmp/ifinder-ws", directoryHint: .isDirectory)
        let claude = InstalledCLIProvider.arguments(
            kind: .claude, model: "claude-sonnet-4-5", effort: "medium", workspace: workspace,
            hasManagedMCPPolicy: false)
        #expect(Self.flagValue("--model", in: claude) == "claude-sonnet-4-5")
        #expect(Self.flagValue("--effort", in: claude) == "medium")
        #expect(claude.contains("--no-session-persistence"))
        #expect(claude.contains("--strict-mcp-config"))
        #expect(Self.flagValue("--max-turns", in: claude) == "1")

        let managed = InstalledCLIProvider.arguments(
            kind: .claude, model: "claude-opus-4-6", effort: nil, workspace: workspace,
            hasManagedMCPPolicy: true)
        #expect(!managed.contains("--strict-mcp-config"))
        #expect(!managed.contains("--effort"))

        let mcpConfig = workspace.appending(path: "ifinder-mcp-1.json")
        let claudeTools = InstalledCLIProvider.arguments(
            kind: .claude, model: "claude-sonnet-4-5", effort: nil, workspace: workspace,
            mcpConfig: mcpConfig, activeServerHandles: ["notes"], roundCap: 4)
        #expect(Self.flagValue("--mcp-config", in: claudeTools) == mcpConfig.path)
        #expect(Self.flagValue("--system-prompt", in: claudeTools) == InstalledCLIProvider.toolSafetyInstructions)
        #expect(Self.flagValue("--max-turns", in: claudeTools) == "4")

        let attachment = workspace.appending(path: "img.png")
        let openCode = InstalledCLIProvider.arguments(
            kind: .openCode, model: "openai/gpt-5", effort: "high", workspace: workspace,
            attachments: [attachment])
        #expect(Self.flagValue("--model", in: openCode) == "openai/gpt-5#high")
        #expect(Self.flagValue("--agent", in: openCode) == InstalledAIKind.openCodeAgent)
        #expect(Self.flagValue("--file", in: openCode) == attachment.path)

        let openCodeDefault = InstalledCLIProvider.arguments(
            kind: .openCode, model: "anthropic/claude-sonnet-4-5", effort: nil, workspace: workspace)
        #expect(Self.flagValue("--model", in: openCodeDefault) == "anthropic/claude-sonnet-4-5")

        let cursor = InstalledCLIProvider.arguments(
            kind: .cursor, model: "composer-2.5", effort: "high", workspace: workspace)
        #expect(Self.flagValue("--model", in: cursor) == "composer-2.5")
        #expect(Self.flagValue("--mode", in: cursor) == "ask")
        #expect(Self.flagValue("--workspace", in: cursor) == workspace.path)
        #expect(!cursor.contains("--effort"))

        #expect(
            InstalledCLIProvider.arguments(
                kind: .codex, model: "gpt-5", effort: "high", workspace: workspace
            ).isEmpty)
    }

    @Test func cliPromptFlattensMultiTurnConversationInOrderWithoutDroppingFollowUps() {
        let request = AIRequest(
            instructions: "Be concise.",
            messages: [
                AIMessage(role: .user, text: "First question"),
                AIMessage(role: .assistant, text: "First answer"),
                AIMessage(role: .user, text: "   "),
                AIMessage(role: .user, text: "Second question")
            ])
        let prompt = InstalledCLIProvider.prompt(for: request)
        #expect(prompt.contains(InstalledCLIProvider.safetyInstructions))
        #expect(prompt.contains("Instructions:\nBe concise."))
        #expect(prompt.contains("User:\nFirst question\n\nAssistant:\nFirst answer\n\nUser:\nSecond question"))

        let toolPrompt = InstalledCLIProvider.prompt(for: request, hasTools: true)
        #expect(toolPrompt.contains(InstalledCLIProvider.toolSafetyInstructions))
    }

    // MARK: Grok catalog and effort defaults

    @Test func grokCatalogOmitsDefaultEffortUntilExplicitlyChosen() throws {
        let output = """
            \u{001B}[32m* grok-4.7-build-fast (default)\u{001B}[0m
            - grok-4.7
            - grok-4.7
            """
        let catalog = InstalledAIModel.grokCatalog(output)
        #expect(catalog.map(\.id) == ["grok-4.7-build-fast", "grok-4.7"])
        let fast = try #require(catalog.first)
        #expect(fast.efforts.map(\.id) == ["low", "medium", "high", "xhigh"])
        #expect(fast.resolvedEffort(nil) == nil)
        #expect(fast.resolvedEffort("low") == "low")
        #expect(fast.resolvedEffort("high") == "high")
        #expect(fast.resolvedEffort("unknown") == nil)

        let claudeModel = InstalledAIModel(
            id: "claude-sonnet-4-5", name: "Claude Sonnet 4.5",
            efforts: [
                ChatGPTSubscription.Effort(id: "low", detail: nil),
                ChatGPTSubscription.Effort(id: "high", detail: nil)
            ])
        #expect(claudeModel.resolvedEffort(nil) == "high")
    }

    @Test func anUnavailableChatRouteNeverFallsThroughToAnotherProvider() {
        let api = AIModelSelection.api(connection: UUID(), model: "test", effort: nil)
        let history = [ChatMessage(role: .user, text: "Local only")]
        var chat = ChatSession(messages: history, model: .appleIntelligence)
        func selected(_ session: ChatSession) -> AIModelSelection? {
            AIChatCoordinator.resolvedModel(for: session, defaultModel: api) { $0 == api }
        }
        #expect(selected(chat) == nil)
        chat.model = nil
        #expect(selected(chat) == nil)
        chat.model = api
        #expect(selected(chat) == api)
        #expect(selected(ChatSession()) == api)
        #expect(AIChatCoordinator.resolvedModel(for: chat, defaultModel: .appleIntelligence) {
            $0 == .appleIntelligence
        } == nil)
    }

    @Test func disablingAppleIntelligenceRefusesSendAndRegenerateWithoutCallingAPIProvider() async throws {
        let suiteName = "iFinder.AIChatDiagnosticTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let aiSettings = AISettingsStore(
            defaults: defaults, isAppleIntelligenceAvailable: { true })
        aiSettings.resolveDefaultModel()
        #expect(aiSettings.defaultModel == .appleIntelligence)

        let connection = AIConnection(name: "Cloud", provider: .openAI, models: ["cloud-model"])
        aiSettings.save(connection)
        let apiModel = AIModelSelection.api(
            connection: connection.id, model: "cloud-model", effort: nil)

        let scratch = try ChatScratch()
        let chat = AIChatState(history: scratch.store)
        let appleProvider = ScriptedProvider(rounds: [[.text("Local answer"), .finished]])
        let apiProvider = ScriptedProvider(rounds: [[.text("Leaked"), .finished]])

        var selectedForFactory: [AIModelSelection] = []
        let factory: (AIModelSelection) -> any AIProvider = { selection in
            selectedForFactory.append(selection)
            return selection == .appleIntelligence ? appleProvider : apiProvider
        }

        #expect(AIChatCoordinator.send("Local secret", in: chat, settings: aiSettings, provider: factory))
        await Self.settled(chat)
        #expect(selectedForFactory == [.appleIntelligence])
        #expect(appleProvider.requests.count == 1)
        #expect(chat.session.model == .appleIntelligence)

        aiSettings.setRoute(.appleIntelligence, enabled: false)
        #expect(aiSettings.defaultModel == apiModel)
        #expect(aiSettings.isRouteEnabled(.api(connection.id)))

        selectedForFactory.removeAll()
        #expect(!AIChatCoordinator.send("Follow-up secret", in: chat, settings: aiSettings, provider: factory))
        #expect(chat.notice != nil)
        chat.report("sentinel")
        #expect(!AIChatCoordinator.regenerate(in: chat, settings: aiSettings, provider: factory))
        #expect(chat.notice != nil && chat.notice != "sentinel")
        #expect(selectedForFactory.isEmpty)
        #expect(apiProvider.requests.isEmpty)
        #expect(chat.session.model == .appleIntelligence)
        #expect(chat.session.messages.map(\.text) == ["Local secret", "Local answer"])
    }

    // MARK: Follow-up turns and stream hygiene

    @Test func followUpSendsFullHistoryAndOneWordEditRunsFreshWithoutStaleState() async throws {
        let scratch = try ChatScratch()
        let chat = AIChatState(history: scratch.store)
        let provider = ScriptedProvider(rounds: [
            [.thinking, .reasoning("Step 1"), .text("Alpha"), .finished],
            [.thinking, .reasoning("Step 2"), .text("Beta"), .finished]
        ])
        let modelA = AIModelSelection.grok(model: "grok-4.7-build-fast", effort: nil)
        let modelB = AIModelSelection.grok(model: "grok-4.7", effort: "low")

        #expect(chat.send("Explain cat", using: provider, model: modelA))
        await Self.settled(chat)
        #expect(chat.session.model == modelA)
        #expect(chat.lastAssistantText == "Alpha")

        chat.setModel(modelB)
        #expect(chat.send("Explain dog", using: provider, model: modelB))
        await Self.settled(chat)
        #expect(chat.session.model == modelB)
        #expect(chat.lastAssistantText == "Beta")

        #expect(provider.requests.count == 2)
        #expect(provider.requests[1].messages.map(\.text) == ["Explain cat", "Alpha", "Explain dog"])
        #expect(chat.session.messages.last?.reasoning.map(\.text) == ["Step 2"])
    }

    @Test func strayEventsAfterFinishedDoNotMutateTheCompletedReply() async throws {
        let scratch = try ChatScratch()
        let chat = AIChatState(history: scratch.store)
        let provider = TrailingEventProvider()
        #expect(chat.send("Hi", using: provider))
        await Self.settled(chat)
        #expect(chat.lastAssistantText == "Clean")
        #expect(chat.session.messages.last?.reasoning.isEmpty == true)
    }

    @Test func grokStreamDecodesThinkingWithoutDuplicatingResultText() {
        let thinkStart = Data(
            #"{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"thinking"}}}"#
                .utf8)
        let thinkDelta = Data(
            #"{"type":"stream_event","event":{"delta":{"type":"thinking_delta","thinking":"Plan"}}}"#.utf8)
        let textDelta = Data(
            #"{"type":"stream_event","event":{"delta":{"type":"text_delta","text":"Answer"}}}"#.utf8)
        let result = Data(
            #"{"type":"result","is_error":false,"result":"Answer","usage":{"input_tokens":11900,"output_tokens":32,"cache_read_input_tokens":500}}"#
                .utf8)

        #expect(
            InstalledAIStreamDecoder.decode(thinkStart, kind: .grok).events == [.thinking, .reasoning("\n\n")])
        #expect(
            InstalledAIStreamDecoder.decode(thinkDelta, kind: .grok).events == [.thinking, .reasoning("Plan")])
        #expect(InstalledAIStreamDecoder.decode(textDelta, kind: .grok).events == [.text("Answer")])

        let finalFrame = InstalledAIStreamDecoder.decode(result, kind: .grok)
        #expect(finalFrame.completed)
        #expect(!finalFrame.events.contains(.text("Answer")))
        #expect(
            finalFrame.events == [
                .usage(AIUsage(inputTokens: 11_900, outputTokens: 32, cachedInputTokens: 500))
            ])
        #expect(AIUsage(inputTokens: 11_900, outputTokens: 32, cachedInputTokens: 500).totalTokens == 11_932)
    }

    private static func flagValue(_ flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }
}

private struct TrailingEventProvider: AIProvider {
    func stream(_ request: AIRequest) -> AIProviderStream {
        AIProviderStream { continuation in
            continuation.yield(.text("Clean"))
            continuation.yield(.finished)
            continuation.yield(.text(" stale"))
            continuation.yield(.reasoning("stale reasoning"))
            continuation.finish()
        }
    }
}
