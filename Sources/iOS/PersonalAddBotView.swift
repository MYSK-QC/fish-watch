import Security
import SwiftUI

enum PersonalGatewayCredential {
    private static func query(for gateway: PersonalGateway) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.mysk.fishwatch.personal-gateway",
            kSecAttrAccount as String: gateway.baseURL.absoluteString,
        ]
    }

    static func read(for gateway: PersonalGateway) -> String? {
        var request = query(for: gateway)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let text = String(data: data, encoding: .utf8)
        else { return nil }
        return PersonalGateway.bearer(text)
    }

    static func save(_ token: String, for gateway: PersonalGateway) throws {
        let request = query(for: gateway)
        let attributes: [String: Any] = [kSecValueData as String: Data(token.utf8)]
        var status = SecItemUpdate(request as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var insert = request
            insert[kSecValueData as String] = Data(token.utf8)
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ChatError(message: "无法保存网关令牌，请解锁手机后再试。") }
    }
}

@MainActor
struct PersonalAddBotView: View {
    let gateway: PersonalGateway
    let openBot: (PersonalBot, String) -> Void
    let manualSetup: () -> Void

    @State private var token: String?
    @State private var overrideToken = ""
    @State private var code = ""
    @State private var id = ""
    @State private var found: PersonalBot?
    @State private var errorText: String?
    @State private var showCredentials: Bool
    @State private var work: Work?
    @Environment(\.dismiss) private var dismiss

    private enum Work: Equatable {
        case pair(String)
        case lookup(id: String, token: String)
    }

    init(gateway: PersonalGateway, savedToken: String?, openBot: @escaping (PersonalBot, String) -> Void,
         manualSetup: @escaping () -> Void) {
        self.gateway = gateway
        self.openBot = openBot
        self.manualSetup = manualSetup
        _token = State(initialValue: savedToken)
        _showCredentials = State(initialValue: savedToken == nil)
    }

    private var activeToken: String? {
        overrideToken.isEmpty ? token : PersonalGateway.bearer(overrideToken)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("机器人 ID") {
                    TextField("输入机器人 ID", text: $id)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit(search)
                        .onChange(of: id) { _, _ in invalidateLookup() }
                    Button("查找", action: search)
                        .disabled(PersonalGateway.botID(id) == nil)
                }
                if let found, found.id == PersonalGateway.botID(id), let activeToken {
                    Section("查找结果") {
                        VStack(alignment: .leading) {
                            Text(found.label).font(.headline)
                            Text(found.id).foregroundStyle(.secondary)
                        }
                        Button("打开会话") { open(found, using: activeToken) }
                    }
                }
                Section("网关连接") {
                    DisclosureGroup(token == nil ? "首次连接" : "更换连接凭据", isExpanded: $showCredentials) {
                        if gateway.pairingEnabled {
                            SecureField("一次性配对码", text: $code)
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                            Button("配对") {
                                guard let code = PersonalGateway.pairingCode(code) else { return }
                                invalidateLookup()
                                work = .pair(code)
                            }
                            .disabled(PersonalGateway.pairingCode(code) == nil)
                        }
                        SecureField("已有令牌", text: $overrideToken)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .onChange(of: overrideToken) { _, _ in invalidateLookup() }
                    }
                    Button("手动配置其他网关", action: manualSetup)
                }
                if work != nil { ProgressView("正在连接网关…") }
                if let errorText {
                    Text(errorText).font(.footnote).foregroundStyle(.red)
                }
            }
            .disabled(work != nil)
            .navigationTitle("添加机器人")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            .task(id: work) {
                guard let work else { return }
                await run(work)
            }
        }
    }

    private func invalidateLookup() {
        found = nil
        errorText = nil
    }

    private func search() {
        guard work == nil, let id = PersonalGateway.botID(id) else { return }
        invalidateLookup()
        guard let activeToken else {
            showCredentials = true
            errorText = gateway.pairingEnabled ? "请先配对，或输入已有令牌。" : "首次连接请输入已有令牌。"
            return
        }
        work = .lookup(id: id, token: activeToken)
    }

    private func open(_ bot: PersonalBot, using credential: String) {
        do {
            try PersonalGatewayCredential.save(credential, for: gateway)
            openBot(bot, credential)
        } catch {
            errorText = (error as? ChatError)?.errorDescription ?? "无法保存网关令牌。"
        }
    }

    private func run(_ requested: Work) async {
        defer { if work == requested { work = nil } }
        do {
            switch requested {
            case .pair(let code):
                let issued = try await gateway.pair(code: code)
                guard work == requested, !Task.isCancelled else { return }
                try PersonalGatewayCredential.save(issued, for: gateway)
                token = issued
                overrideToken = ""
                self.code = ""
                showCredentials = false
            case .lookup(let id, let token):
                let bot = try await gateway.lookup(botID: id, token: token)
                guard work == requested, !Task.isCancelled else { return }
                found = bot
            }
        } catch {
            guard work == requested, !Task.isCancelled else { return }
            errorText = (error as? ChatError)?.errorDescription ?? "连不上网关，请检查网络后重试。"
        }
    }
}
