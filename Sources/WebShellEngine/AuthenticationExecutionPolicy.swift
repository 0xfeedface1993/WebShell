import Foundation

/// 本次认证实际捕获的规则与身份。值不含认证材料或已有会话；验证通过后
/// Resolver 继续执行同一 provider，不因验证期间 catalog 更新而重新匹配。
public struct AuthenticationExecutionDescriptor: Sendable {
    public let snapshot: RuleBundleSnapshot
    public let provider: ProviderRule
    public let workflow: WorkflowDefinition
    public let sessionKey: AuthSessionKey
    public let sourceURL: URL
    public let maximumAuthenticationAttempts: Int
}

/// 在首次会话读取、材料读取与认证 HTTP 前验证；抛错原样向上传播。
/// 此端口绑定规则值，不冻结 CapabilityRegistry 中可替换的 handler。
public typealias AuthenticationExecutionValidator =
    @Sendable (AuthenticationExecutionDescriptor) async throws -> Void

/// 只控制 resolve 的隐式认证；显式 authenticate/runWorkflow 保留原能力。
public enum ImplicitAuthenticationBehavior: Sendable {
    case automatic
    case externalAuthenticationRequired
}

/// 本轮 resolve 需要宿主处理认证的事实，不是认证授权或可重放请求的凭据。
/// expiredSession 前的一轮下载工作可能已经发送 HTTP；宿主仍需判断重放资格。
public struct ExternalAuthenticationRequired: Error, Sendable {
    public enum Reason: Sendable {
        case missingSession
        case expiredSession
    }

    public let sessionKey: AuthSessionKey
    public let providerID: String
    public let reason: Reason
}
