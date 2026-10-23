import Foundation
import Testing
@testable import WebShell

@Suite("认证执行值验证与外部恢复端口", .timeLimit(.minutes(1)))
struct AuthenticationExecutionPolicyTests {
    @Test("验证中激活B仍执行捕获A，下次才执行B")
    func capturedBundleSurvivesActivation() async throws {
        let fixture = try await PolicyResolverFixture()
        let barrier = PolicyBarrier()
        let task = Task {
            try await fixture.resolver.authenticate(hostURL: policyURL, accountID: "fixture", validating: { descriptor in
                #expect(descriptor.snapshot.bundle.bundleVersion == "A")
                #expect(descriptor.provider.id == "policy-provider")
                #expect(descriptor.workflow == descriptor.snapshot.bundle.authWorkflows.first)
                #expect(descriptor.sessionKey == policyKey)
                #expect(descriptor.sourceURL == policyURL)
                #expect(descriptor.maximumAuthenticationAttempts == 2)
                try await barrier.wait()
            })
        }
        do {
            try await barrier.waitUntilEntered()
            try await fixture.activate(version: "B")
            await barrier.release()
            let first = try await task.value
            #expect(first.cookies.first?.value == "auth-A")
            let second = try await fixture.resolver.authenticate(hostURL: policyURL, accountID: "fixture", validating: {
                #expect($0.snapshot.bundle.bundleVersion == "B")
            })
            #expect(second.cookies.first?.value == "auth-B")
            #expect(await fixture.recorder.paths() == ["/auth-A", "/auth-B"])
        } catch {
            await barrier.release(); task.cancel(); _ = await task.result
            throw error
        }
    }

    @Test("验证拒绝不读材料、不发送、不改变已有会话")
    func rejectedValidationHasNoSideEffects() async throws {
        let fixture = try await PolicyResolverFixture()
        let original = AuthSession(key: policyKey, values: ["old": .string("preserved")])
        await fixture.store.store(original)
        do {
            _ = try await fixture.resolver.authenticate(hostURL: policyURL, accountID: "fixture", validating: { _ in
                throw PolicyFixtureError.rejected
            })
            Issue.record("应原样抛出验证拒绝")
        } catch PolicyFixtureError.rejected { }
        #expect(await fixture.recorder.requests.isEmpty)
        #expect(await fixture.recorder.materialsRead.isEmpty)
        #expect(await fixture.store.session(for: policyKey) == original)
    }

    @Test("validator返回成功但任务已取消，在材料与HTTP前停下")
    func cancellationAfterValidation() async throws {
        let fixture = try await PolicyResolverFixture()
        let barrier = PolicyBarrier()
        let task = Task {
            try await fixture.resolver.authenticate(hostURL: policyURL, accountID: "fixture", validating: { _ in
                // 故意吞掉validator等待的取消；Resolver返回后的检查必须仍拦住。
                do { try await barrier.wait() } catch is CancellationError { }
            })
        }
        do {
            try await barrier.waitUntilEntered()
            task.cancel()
            do { _ = try await task.value; Issue.record("应取消") } catch is CancellationError { }
            #expect(await fixture.recorder.requests.isEmpty)
            #expect(await fixture.recorder.materialsRead.isEmpty)
            #expect(await fixture.store.session(for: policyKey) == nil)
        } catch {
            await barrier.release(); task.cancel(); _ = await task.result
            throw error
        }
    }

    @Test("账号模板与显式账号都匹配descriptor、材料request和最终session", arguments: [false, true])
    func accountIdentity(explicit: Bool) async throws {
        let fixture = try await PolicyResolverFixture()
        let expected = explicit ? "explicit" : "template"
        let session = try await fixture.resolver.authenticate(hostURL: policyURL,
            accountID: explicit ? expected : nil, variables: ["account": .string("template")], validating: {
                #expect($0.sessionKey.accountID == expected)
            })
        #expect(session.key.accountID == expected)
        #expect(await fixture.recorder.materialsRead.first?.accountID == expected)
    }

    @Test("external缺失会话在HTTP与材料前返回typed事实")
    func externalMissingSession() async throws {
        let fixture = try await PolicyResolverFixture()
        do {
            _ = try await fixture.resolver.resolve(.init(sourceURL: policyURL, accountID: "fixture"),
                authentication: .externalAuthenticationRequired)
            Issue.record("应返回缺少会话")
        } catch let error as ExternalAuthenticationRequired {
            #expect(error.sessionKey == policyKey)
            #expect(error.providerID == "policy-provider")
            if case .missingSession = error.reason { } else { Issue.record("错误原因") }
        }
        #expect(await fixture.recorder.requests.isEmpty)
        #expect(await fixture.recorder.materialsRead.isEmpty)
        #expect(await fixture.store.session(for: policyKey) == nil)
    }

    @Test("external过期拒绝在发布本轮cookie之前，不失效旧会话或重跑")
    func externalExpiredDoesNotPublish() async throws {
        let fixture = try await PolicyResolverFixture(expired: true)
        let original = AuthSession(key: policyKey, cookies: [
            SerializableCookie(name: "SID", value: "old", domain: "policy.example.test", path: "/")
        ])
        await fixture.store.store(original)
        do {
            _ = try await fixture.resolver.resolve(.init(sourceURL: policyURL, accountID: "fixture"),
                authentication: .externalAuthenticationRequired)
            Issue.record("应返回过期")
        } catch let error as ExternalAuthenticationRequired {
            #expect(error.sessionKey == policyKey)
            if case .expiredSession = error.reason { } else { Issue.record("错误原因") }
        }
        #expect(await fixture.recorder.paths() == ["/download"])
        #expect(await fixture.recorder.materialsRead.isEmpty)
        #expect(await fixture.store.session(for: policyKey) == original)
    }

    @Test("external可用会话正常发布本轮cookie")
    func externalSuccessfulRefresh() async throws {
        let fixture = try await PolicyResolverFixture()
        await fixture.store.store(AuthSession(key: policyKey, values: ["existing": .bool(true)]))
        let result = try await fixture.resolver.resolve(.init(sourceURL: policyURL, accountID: "fixture"),
            authentication: .externalAuthenticationRequired)
        #expect(result.url.path == "/file")
        #expect(await fixture.recorder.paths() == ["/download"])
        #expect(await fixture.store.session(for: policyKey)?.cookies.first?.value == "download-refresh")
    }

    @Test("optional provider无session仍能下载，显式认证仍执行")
    func optionalProvider() async throws {
        let fixture = try await PolicyResolverFixture(required: false)
        _ = try await fixture.resolver.resolve(.init(sourceURL: policyURL, accountID: "fixture"),
            authentication: .externalAuthenticationRequired)
        _ = try await fixture.resolver.authenticate(hostURL: policyURL, accountID: "fixture")
        #expect(await fixture.recorder.paths() == ["/download", "/auth-A"])
    }

    @Test("旧方法引用完整签名与automatic过期恢复保持")
    func originalSignaturesAndAutomaticRecovery() async throws {
        let fixture = try await PolicyResolverFixture(expired: true)
        let authenticate: (URL, String?, [String: RuntimeValue]) async throws -> AuthSession = fixture.resolver.authenticate
        let resolve: (DownloadResolveRequest) async throws -> ResolvedDownloadRequest = fixture.resolver.resolve
        await fixture.store.store(AuthSession(key: policyKey, values: ["old": .bool(true)]))
        _ = try await resolve(.init(sourceURL: policyURL, accountID: "fixture"))
        #expect(await fixture.recorder.paths() == ["/download", "/auth-A", "/download"])
        _ = try await authenticate(policyURL, "fixture", [:])
        #expect(await fixture.recorder.materialsRead.count == 2)
    }

    @Test("缺少bundle时保持原错误，validator不执行")
    func missingBundlePreservesError() async throws {
        let recorder = PolicyRecorder()
        let resolver = DownloadResolver(catalog: RuleCatalog(), httpClient: recorder,
            capabilityRegistry: .standard(), authMaterialProvider: recorder)
        do {
            _ = try await resolver.authenticate(hostURL: policyURL, validating: { _ in
                Issue.record("无bundle不应调用validator")
            })
            Issue.record("应缺少bundle")
        } catch let error as RuleEngineError {
            if case .missingActiveBundle = error { } else { Issue.record("原错误不应变化") }
        }
        #expect(await recorder.requests.isEmpty)
        #expect(await recorder.materialsRead.isEmpty)
    }

    @Test("并发validator只影响自己的调用")
    func validatorsArePerInvocation() async throws {
        let fixture = try await PolicyResolverFixture()
        async let rejected: Void = reject()
        let allowed = try await fixture.resolver.authenticate(hostURL: policyURL, accountID: "allowed", validating: {
            #expect($0.sessionKey.accountID == "allowed")
        })
        try await rejected
        #expect(allowed.key.accountID == "allowed")
        #expect(await fixture.recorder.paths() == ["/auth-A"])
        #expect(await fixture.recorder.materialsRead.first?.accountID == "allowed")
        @Sendable func reject() async throws {
            do {
                _ = try await fixture.resolver.authenticate(hostURL: policyURL, accountID: "rejected", validating: { _ in
                    throw PolicyFixtureError.rejected
                })
                Issue.record("应拒绝")
            } catch PolicyFixtureError.rejected { }
        }
    }
}

private struct PolicyResolverFixture: Sendable {
    let catalog = RuleCatalog()
    let registry = CapabilityRegistry.standard()
    let store = AuthSessionStore()
    let recorder: PolicyRecorder
    var resolver: DownloadResolver {
        DownloadResolver(catalog: catalog, httpClient: recorder, capabilityRegistry: registry,
            authSessionStore: store, authMaterialProvider: recorder)
    }
    init(required: Bool = true, expired: Bool = false) async throws {
        recorder = PolicyRecorder(expireWhenUnauthenticated: expired)
        try await activate(version: "A", required: required)
    }
    func activate(version: String, required: Bool = true) async throws {
        let sync = ConfigSyncClient(remoteSource: StaticRuleBundleRemoteSource(bundle: try policyBundle(version: version, required: required)),
            store: InMemoryRuleBundleStore(), catalog: catalog, capabilityRegistry: registry)
        _ = try await sync.sync()
    }
}

private let policyURL = URL(string: "https://policy.example.test/download")!
private let policyKey = AuthSessionKey(providerFamily: "policy-fixture", accountID: "fixture")
private enum PolicyFixtureError: Error { case rejected, deadline }

private func policyBundle(version: String = "A", required: Bool = true) throws -> RuleBundle {
    let json = """
    {"schemaVersion":1,"bundleVersion":"\(version)","sharedFragments":[],"capabilityRefs":[],
     "providers":[{"id":"policy-provider","providerFamily":"policy-fixture",
       "matchers":[{"hosts":["policy.example.test"],"hostSuffixes":[]}],
       "accountScope":"providerFamily","downloadWorkflowID":"download","authWorkflowID":"auth",
       "authPolicy":{"requiresAuthentication":\(required),"materialKeys":["username"],
         "accountIDTemplate":"{{input.variables.account}}",
         "expireConditions":[{"source":"page.body","comparator":"equals","expected":"EXPIRED"}]},"metadata":{}}],
     "authWorkflows":[{"id":"auth","steps":[{"type":"http","http":{
       "output":"loginResponse","method":"POST","urlTemplate":"https://policy.example.test/auth-\(version)",
       "headers":{},"bodyTemplate":"{{materials.username}}","attachAuthSession":false,
       "persistResponseCookies":true,"followRedirects":false}}]}],
     "downloadWorkflows":[{"id":"download","steps":[{"type":"http","http":{
       "output":"page","method":"GET","urlTemplate":"{{input.sourceURL}}","headers":{},
       "attachAuthSession":true,"persistResponseCookies":true,"followRedirects":false}},
       {"type":"emitRequest","emitRequest":{"method":"GET","urlTemplate":"https://policy.example.test/file",
       "headers":{},"attachAuthSession":true,"filenameHints":{},
       "retryHints":{"maxAttempts":1,"backoffSeconds":0,"retryableStatusCodes":[]}}}]}]}
    """
    return try JSONDecoder().decode(RuleBundle.self, from: Data(json.utf8))
}

private actor PolicyRecorder: HTTPClient, AuthMaterialProvider {
    private(set) var requests: [HTTPRequestData] = []
    private(set) var materialsRead: [AuthMaterialRequest] = []
    let expireWhenUnauthenticated: Bool

    init(expireWhenUnauthenticated: Bool = false) {
        self.expireWhenUnauthenticated = expireWhenUnauthenticated
    }

    func materials(for request: AuthMaterialRequest) async throws -> [String: RuntimeValue] {
        materialsRead.append(request)
        return ["username": .string(request.accountID)]
    }

    func send(_ request: HTTPRequestData) async throws -> HTTPResponseData {
        try Task.checkCancellation()
        requests.append(request)
        let isAuth = request.url.path.hasPrefix("/auth-")
        let expired = !isAuth && expireWhenUnauthenticated
            && !(request.headers["Cookie"] ?? "").contains("auth-")
        let value = isAuth ? String(request.url.path.dropFirst()) : "download-refresh"
        return HTTPResponseData(statusCode: 200, url: request.url, headers: [:],
            body: expired ? "EXPIRED" : "OK",
            cookies: [SerializableCookie(name: "SID", value: value, domain: "policy.example.test", path: "/")])
    }

    func paths() -> [String] { requests.map { $0.url.path } }
}

// 所有轮询在调用者任务内，5秒截止且响应取消；没有永久sleep/无界continuation。
private actor PolicyBarrier {
    private var entered = false
    private var released = false
    func wait() async throws {
        entered = true
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !released {
            guard ContinuousClock.now < deadline else { throw PolicyFixtureError.deadline }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func waitUntilEntered() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !entered {
            guard ContinuousClock.now < deadline else { throw PolicyFixtureError.deadline }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
    func release() { released = true }
}
