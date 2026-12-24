import SwiftUI

/// 上汽仓储：WKWebView 打开上汽 VWMS 移动端，登录由用户自己在 App 内完成，
/// 登录态存在网页 Cookie 里（持久化）；原生扫码替代网页慢扫描。
@main
struct VWMSApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
