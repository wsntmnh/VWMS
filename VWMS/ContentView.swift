import SwiftUI
import WebKit
import AVFoundation
import UIKit
import Security
import CryptoKit


// MARK: - 账号密码本机存储（Keychain）

struct SavedCredential: Codable {
    var username: String
    var password: String
}

enum CredentialStore {
    private static let service = "com.shidongliang.vwms.credentials"
    private static let account = "vwms-login"

    static func load() -> SavedCredential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(SavedCredential.self, from: data)
    }

    @discardableResult
    static func save(_ credential: SavedCredential) -> Bool {
        guard let data = try? JSONEncoder().encode(credential) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        if status == errSecItemNotFound {
            var add = query
            attributes.forEach { add[$0.key] = $0.value }
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// WKScriptMessageHandler 强引用代理，避免 webView 配置与 model 循环引用。
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - 启动页面

/// 打开软件登录成功/首页加载后自动直达的页面（账号页可改，持久化）。
enum StartupPage: String, CaseIterable, Identifiable {
    case offlineScan
    case inboundScan
    case outboundScan
    case inventoryQuery
    case home

    var id: String { rawValue }

    var label: String {
        switch self {
        case .offlineScan: return "下线扫描"
        case .inboundScan: return "入库扫描"
        case .outboundScan: return "出库扫描"
        case .inventoryQuery: return "库存查询"
        case .home: return "首页"
        }
    }

    /// 一级模块 → 二级子项；首页不需要导航。
    var route: (parent: String, child: String)? {
        switch self {
        case .offlineScan: return ("下线管理", "下线扫描")
        case .inboundScan: return ("入库管理", "入库扫描")
        case .outboundScan: return ("出库管理", "出库扫描")
        case .inventoryQuery: return ("库存管理", "库存查询")
        case .home: return nil
        }
    }
}

// MARK: - 网页模型

final class WebViewModel: NSObject, ObservableObject {
    static let homeURL = URL(string: "https://vwms-pv.saicmotor.com/mobile/")!

    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var loadError: String?
    @Published var toast: String?
    @Published var pendingExternalURL: URL?
    @Published var savedUsername: String?
    @Published var autoFillEnabled: Bool {
        didSet { UserDefaults.standard.set(autoFillEnabled, forKey: "vwms.autofill.enabled") }
    }
    @Published var autoLoginEnabled: Bool {
        didSet { UserDefaults.standard.set(autoLoginEnabled, forKey: "vwms.autologin.enabled") }
    }
    @Published var pendingSaveCredential: SavedCredential?
    @Published var startupPage: StartupPage {
        didSet { UserDefaults.standard.set(startupPage.rawValue, forKey: "vwms.startup.page") }
    }
    /// 启动直达只在每次启动首次到达首页时跳一次；之后手动返回首页不再拽回去。
    private var startupNavigationDone = false
    private var startupNavigationAttempts = 0
    private var declinedFingerprints: Set<String> = []
    /// 自动登录防循环：上次自动点击登录的时间与在途标记。
    private var lastAutoLoginAttemptAt: Date?
    private var autoLoginAttemptInFlight = false
    private var lastCaptchaToastAt: Date?

    let webView: WKWebView
    private var toastTask: Task<Void, Never>?

    override init() {
        UserDefaults.standard.register(defaults: ["vwms.autofill.enabled": true,
                                                  "vwms.autologin.enabled": true])
        autoFillEnabled = UserDefaults.standard.bool(forKey: "vwms.autofill.enabled")
        autoLoginEnabled = UserDefaults.standard.bool(forKey: "vwms.autologin.enabled")
        startupPage = StartupPage(
            rawValue: UserDefaults.standard.string(forKey: "vwms.startup.page") ?? ""
        ) ?? .offlineScan
        savedUsername = CredentialStore.load()?.username
        let config = WKWebViewConfiguration()
        // 默认数据存储：Cookie 持久化，登录一次后保持登录。
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.addUserScript(
            WKUserScript(source: Self.credentialScript,
                         injectionTime: .atDocumentEnd,
                         forMainFrameOnly: false))
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        config.userContentController.add(WeakScriptMessageHandler(self), name: "vwmsCred")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        loadHome()
    }

    func loadHome() {
        loadError = nil
        webView.load(URLRequest(url: Self.homeURL))
    }

    func reload() {
        loadError = nil
        if webView.url == nil {
            loadHome()
        } else {
            webView.reload()
        }
    }

    func goBack() {
        if webView.canGoBack { webView.goBack() }
    }

    func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if !Task.isCancelled {
                await MainActor.run { self?.toast = nil }
            }
        }
    }

    /// 打开扫码前，先给当前聚焦的输入框打标记，扫完优先填回它。
    func markFocusedInput() {
        let js = """
        (function(){
          document.querySelectorAll('[data-vwms-target]').forEach(function(e){e.removeAttribute('data-vwms-target');});
          var a = document.activeElement;
          if (a && (a.tagName === 'INPUT' || a.tagName === 'TEXTAREA' || a.isContentEditable)) {
            a.setAttribute('data-vwms-target', '1');
            return 'marked';
          }
          return 'none';
        })()
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    /// 把扫码结果填入网页输入框：优先 placeholder 含 VIN 的输入框
    /// （操作页形态：VIN 标签 +「请输入VIN」输入框 + 扫码图标），
    /// 其次扫码前聚焦的、当前聚焦的，再找第一个可见文本输入框。
    /// 填入后触发 input/change、Enter 按键、blur，促使页面自动查询加载；
    /// 绝不自动点提交/确认按钮，入库出库由用户自己确认。
    /// 系统里只要车架号后 6 位：扫码结果取最后 6 位填入，
    /// 剪贴板和提示也都是这后 6 位；结果不足 6 位则原样填入。
    func fillScannedValue(_ rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = trimmed.count > 6 ? String(trimmed.suffix(6)) : trimmed
        UIPasteboard.general.string = value
        guard let data = try? JSONSerialization.data(withJSONObject: [value]),
              let json = String(data: data, encoding: .utf8) else {
            showToast("已复制 \(value)，长按输入框粘贴")
            return
        }
        let js = """
        (function(){
          var v = \(json)[0];
          function docs(root, out){
            out.push(root);
            try {
              var frames = root.querySelectorAll('iframe');
              for (var i = 0; i < frames.length; i++) {
                try { if (frames[i].contentDocument) docs(frames[i].contentDocument, out); } catch(e) {}
              }
            } catch(e) {}
            return out;
          }
          function usable(el){
            if (!el) return false;
            if (el.disabled || el.readOnly) return false;
            var tag = el.tagName;
            if (tag === 'INPUT') {
              var t = (el.type || 'text').toLowerCase();
              if (['hidden','checkbox','radio','file','submit','button','reset','image','password'].indexOf(t) >= 0) return false;
            } else if (tag !== 'TEXTAREA' && !el.isContentEditable) {
              return false;
            }
            var r = el.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) return false;
            var s = el.ownerDocument.defaultView.getComputedStyle(el);
            if (s.display === 'none' || s.visibility === 'hidden') return false;
            return true;
          }
          var allDocs = docs(document, []);
          var target = null;
          // 优先 placeholder 含 VIN 的输入框（操作页的 VIN 输入框）。
          for (var d0 = 0; d0 < allDocs.length && !target; d0++) {
            var vinList = allDocs[d0].querySelectorAll('input, textarea');
            for (var vi = 0; vi < vinList.length; vi++) {
              var ph = (vinList[vi].getAttribute('placeholder') || '').toUpperCase();
              if (ph.indexOf('VIN') >= 0 && usable(vinList[vi])) { target = vinList[vi]; break; }
            }
          }
          for (var d = 0; d < allDocs.length && !target; d++) {
            var marked = allDocs[d].querySelector('[data-vwms-target]');
            if (usable(marked)) target = marked;
          }
          if (!target) {
            for (var d2 = 0; d2 < allDocs.length && !target; d2++) {
              var a = allDocs[d2].activeElement;
              if (usable(a)) target = a;
            }
          }
          if (!target) {
            for (var d3 = 0; d3 < allDocs.length && !target; d3++) {
              var list = allDocs[d3].querySelectorAll('input, textarea, [contenteditable="true"]');
              for (var i = 0; i < list.length; i++) {
                if (usable(list[i])) { target = list[i]; break; }
              }
            }
          }
          if (!target) return 'nofield';
          target.focus();
          if (target.isContentEditable) {
            target.textContent = v;
          } else {
            var proto = target.tagName === 'TEXTAREA' ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
            var setter = Object.getOwnPropertyDescriptor(proto, 'value');
            if (setter && setter.set) { setter.set.call(target, v); } else { target.value = v; }
          }
          target.dispatchEvent(new Event('input', {bubbles: true}));
          target.dispatchEvent(new Event('change', {bubbles: true}));
          // 模拟回车 + 失焦，促使页面按 VIN 自动查询加载结果。
          // 只发按键事件，不点任何提交/确认按钮。
          var win = target.ownerDocument.defaultView || window;
          ['keydown', 'keypress', 'keyup'].forEach(function(type){
            var ev;
            try {
              ev = new win.KeyboardEvent(type, {key: 'Enter', code: 'Enter', bubbles: true, cancelable: true});
            } catch(e) {
              ev = target.ownerDocument.createEvent('Event');
              ev.initEvent(type, true, true);
              ev.key = 'Enter';
            }
            try { Object.defineProperty(ev, 'keyCode', {value: 13}); } catch(e) {}
            try { Object.defineProperty(ev, 'which', {value: 13}); } catch(e) {}
            target.dispatchEvent(ev);
          });
          target.blur();
          target.removeAttribute('data-vwms-target');
          return 'filled';
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            DispatchQueue.main.async {
                if (result as? String) == "filled" {
                    self?.showToast("已填入 \(value)，确认后再提交")
                } else {
                    self?.showToast("已复制 \(value)，点输入框长按粘贴")
                }
            }
        }
    }


    // MARK: 快捷直达

    @Published var isQuickNavigating = false

    /// 快捷直达：按文字精确匹配点击一级模块，轮询等待二级子项出现后点击。
    /// 已在二级页时直接点子项；找不到时点「首页」或自动返回上一级
    /// （最多 2 级）再重试；仍找不到提示手动点。只点菜单入口，
    /// 不点任何提交/确认按钮。
    func quickNavigate(parent: String, child: String,
                       completion: ((Bool) -> Void)? = nil) {
        guard !isQuickNavigating else { return }
        isQuickNavigating = true
        showToast("正在打开\(child)…")
        let body = """
        function sleep(ms){ return new Promise(function(r){ setTimeout(r, ms); }); }
        function docs(root, out){
          out.push(root);
          try {
            var frames = root.querySelectorAll('iframe');
            for (var i = 0; i < frames.length; i++) {
              try { if (frames[i].contentDocument) docs(frames[i].contentDocument, out); } catch(e) {}
            }
          } catch(e) {}
          return out;
        }
        function visible(el){
          var r = el.getBoundingClientRect();
          if (r.width <= 0 || r.height <= 0) return false;
          var s = el.ownerDocument.defaultView.getComputedStyle(el);
          return s.display !== 'none' && s.visibility !== 'hidden';
        }
        function findExact(text){
          var all = docs(document, []);
          var best = null, bestArea = 0;
          for (var d = 0; d < all.length; d++) {
            var els = all[d].querySelectorAll('a, button, div, span, li, p, td');
            for (var i = 0; i < els.length; i++) {
              var el = els[i];
              var t = ((el.innerText || el.textContent || '') + '').trim();
              if (t !== text) continue;
              if (!visible(el)) continue;
              var r = el.getBoundingClientRect();
              var area = r.width * r.height;
              // 取面积最小的精确匹配元素（卡片里的文字），点击会冒泡到卡片。
              if (!best || area < bestArea) { best = el; bestArea = area; }
            }
          }
          return best;
        }
        function tap(el){
          try { el.scrollIntoView({block: 'center'}); } catch(e) {}
          el.click();
        }
        async function waitFor(text, timeoutMs){
          var waited = 0;
          while (waited <= timeoutMs) {
            var el = findExact(text);
            if (el) return el;
            await sleep(200);
            waited += 200;
          }
          return null;
        }
        function pageMark(){
          try { return location.href + '|' + ((document.body && document.body.innerText) || '').slice(0, 200); }
          catch(e) { return ''; }
        }
        async function waitChange(before, timeoutMs){
          var waited = 0;
          while (waited <= timeoutMs) {
            if (pageMark() !== before) return true;
            if (findExact(child) || findExact(parent) || findExact('首页')) return true;
            await sleep(200);
            waited += 200;
          }
          return false;
        }
        // 返回上一级：先点页面左上返回元素，找不到用 history.back()。
        function goBack(){
          var sels = ['.van-nav-bar__left', '.van-icon-arrow-left',
                      '[class*="nav-bar__left"]', '[class*="icon-arrow-left"]',
                      '.van-nav-bar .van-icon'];
          var all = docs(document, []);
          for (var d = 0; d < all.length; d++) {
            for (var s = 0; s < sels.length; s++) {
              var els = [];
              try { els = all[d].querySelectorAll(sels[s]); } catch(e) {}
              for (var i = 0; i < els.length; i++) {
                if (!visible(els[i])) continue;
                var t = els[i];
                try {
                  var anc = t.closest('a, button, [role="button"], .van-nav-bar__left');
                  if (anc && visible(anc)) t = anc;
                } catch(e) {}
                t.click();
                return true;
              }
            }
          }
          try { history.back(); return true; } catch(e) { return false; }
        }
        // 找不到入口时自动返回上一级再重试，最多返回 2 级
        //（操作页→二级页→首页），总时长约 8 秒。
        var deadline = Date.now() + 8000;
        var backs = 0;
        while (Date.now() < deadline) {
          // 已在二级页（子项直接可见）：直接点子项。
          var childEl = findExact(child);
          if (childEl) { tap(childEl); return 'ok'; }
          var parentEl = findExact(parent);
          if (!parentEl) {
            // 首页底部有「首页」页签时先点它再找一级模块。
            var homeEl = findExact('首页');
            if (homeEl) {
              var beforeHome = pageMark();
              tap(homeEl);
              await waitChange(beforeHome, 2000);
              parentEl = await waitFor(parent, 2000);
            }
          }
          if (parentEl) {
            tap(parentEl);
            var target = await waitFor(child, 3000);
            if (target) { tap(target); return 'ok'; }
          }
          if (backs >= 2) break;
          var before = pageMark();
          if (!goBack()) break;
          backs++;
          await waitChange(before, 2000);
        }
        return 'notfound';
        """
        webView.callAsyncJavaScript(body,
                                    arguments: ["parent": parent, "child": child],
                                    in: nil,
                                    in: .page) { [weak self] result in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isQuickNavigating = false
                switch result {
                case .success(let value):
                    if (value as? String) == "ok" {
                        self.showToast("已打开\(child)")
                        completion?(true)
                    } else {
                        self.showToast("没找到\(child)入口，请手动点")
                        completion?(false)
                    }
                case .failure:
                    self.showToast("没找到\(child)入口，请手动点")
                    completion?(false)
                }
            }
        }
    }

    // MARK: 启动直达

    /// 首页已加载（登录成功或 Cookie 保持登录）：自动跳到启动页面。
    /// 只跳一次：成功或重试 3 次仍失败后标记完成，之后手动返回
    /// 首页不会再被拽回去；启动页面选「首页」则不跳。
    func handleHomeReady() {
        guard !startupNavigationDone, !isQuickNavigating else { return }
        guard let route = startupPage.route else {
            startupNavigationDone = true
            return
        }
        guard startupNavigationAttempts < 3 else {
            startupNavigationDone = true
            return
        }
        startupNavigationAttempts += 1
        // 等首页菜单渲染稳定再点，避免点到未就绪的元素。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.startupNavigationDone, !self.isQuickNavigating else { return }
            self.quickNavigate(parent: route.parent, child: route.child) { [weak self] ok in
                guard let self else { return }
                if ok || self.startupNavigationAttempts >= 3 {
                    self.startupNavigationDone = true
                } else {
                    // 失败时确认还停在首页才重试，用户已手动进其它页就不拽。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                        self?.checkStartupHome()
                    }
                }
            }
        }
    }

    /// 兜底检测：页面上同时出现至少 3 个一级模块且没有密码框，
    /// 判定已到首页（二级页只有标题一个模块名，不会误判）。
    func checkStartupHome() {
        guard !startupNavigationDone else { return }
        let js = """
        (function(){
          var modules = ['下线管理','入库管理','备车管理','出库管理',
                         '库存管理','库内管理','选装车管理'];
          var found = {};
          var els = document.querySelectorAll('a, button, div, span, li, p, td');
          for (var i = 0; i < els.length; i++) {
            var el = els[i];
            var t = ((el.innerText || el.textContent || '') + '').trim();
            if (modules.indexOf(t) < 0 || found[t]) continue;
            var r = el.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) continue;
            var s = getComputedStyle(el);
            if (s.display === 'none' || s.visibility === 'hidden') continue;
            found[t] = true;
          }
          var inputs = document.querySelectorAll('input[type=password]');
          for (var j = 0; j < inputs.length; j++) {
            var pr = inputs[j].getBoundingClientRect();
            if (pr.width > 0 && pr.height > 0) return false;
          }
          return Object.keys(found).length >= 3;
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            if (result as? Bool) == true {
                self?.handleHomeReady()
            }
        }
    }

    // MARK: 账号密码自动记录与填充

    /// 注入网页：检测密码框；点登录/提交/回车时把账号密码发给原生；
    /// 密码框出现时通知原生自动填充。只在上汽域名页面由原生侧校验接收。
    static let credentialScript = """
    (function(){
      if (window.__vwmsCredInstalled) return;
      window.__vwmsCredInstalled = true;
      function visible(el){
        if (!el || el.disabled) return false;
        var r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) return false;
        var s = getComputedStyle(el);
        return s.display !== 'none' && s.visibility !== 'hidden';
      }
      function fields(){
        var pw = null;
        var inputs = document.querySelectorAll('input');
        for (var i = 0; i < inputs.length; i++) {
          if ((inputs[i].type || '').toLowerCase() === 'password' && visible(inputs[i])) { pw = inputs[i]; break; }
        }
        if (!pw) return null;
        var user = null;
        for (var j = 0; j < inputs.length; j++) {
          if (inputs[j] === pw) break;
          var t = (inputs[j].type || 'text').toLowerCase();
          if (['text','email','tel','number',''].indexOf(t) >= 0 && visible(inputs[j]) && !inputs[j].readOnly) user = inputs[j];
        }
        return user ? {user: user, pw: pw} : null;
      }
      function send(){
        var f = fields();
        if (!f) return;
        var u = (f.user.value || '').trim();
        var p = f.pw.value || '';
        if (!u || !p) return;
        try { window.webkit.messageHandlers.vwmsCred.postMessage({type:'credential', username:u, password:p}); } catch(e) {}
      }
      function ready(){
        if (fields()) {
          try { window.webkit.messageHandlers.vwmsCred.postMessage({type:'loginReady'}); } catch(e) {}
        }
      }
      // 首页判定：至少 3 个一级模块可见且无密码框（登录成功进首页时通知原生直达启动页）。
      function homeReady(){
        if (fields()) return false;
        var modules = ['下线管理','入库管理','备车管理','出库管理',
                       '库存管理','库内管理','选装车管理'];
        var found = {};
        var els = document.querySelectorAll('a, button, div, span, li, p, td');
        for (var i = 0; i < els.length; i++) {
          var t = ((els[i].innerText || els[i].textContent || '') + '').trim();
          if (modules.indexOf(t) < 0 || found[t]) continue;
          if (visible(els[i])) found[t] = true;
        }
        return Object.keys(found).length >= 3;
      }
      document.addEventListener('submit', function(){ send(); }, true);
      document.addEventListener('click', function(e){
        var el = e.target && e.target.closest ? e.target.closest('button, input[type=submit], a, [role=button]') : null;
        if (!el) return;
        var text = ((el.innerText || el.value || '') + '').trim();
        if ((el.type || '').toLowerCase() === 'submit' || /登录|登陆|登 录/.test(text)) send();
      }, true);
      document.addEventListener('keydown', function(e){
        if (e.key === 'Enter' && e.target && (e.target.type || '').toLowerCase() === 'password') send();
      }, true);
      var lastReady = 0;
      var lastHomeReady = 0;
      function checkReady(){
        var now = Date.now();
        if (now - lastReady >= 1500 && fields()) { lastReady = now; ready(); }
        if (now - lastHomeReady >= 1500 && homeReady()) {
          lastHomeReady = now;
          try { window.webkit.messageHandlers.vwmsCred.postMessage({type:'homeReady'}); } catch(e) {}
        }
      }
      try {
        new MutationObserver(checkReady).observe(document.documentElement, {childList:true, subtree:true});
      } catch(e) {}
      setTimeout(checkReady, 300);
      setTimeout(checkReady, 1200);
    })();
    """

    private func fingerprint(_ c: SavedCredential) -> String {
        let digest = SHA256.hash(data: Data((c.username + "\u{1}" + c.password).utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func handleCapturedCredential(_ credential: SavedCredential) {
        if let existing = CredentialStore.load() {
            if existing.username == credential.username && existing.password == credential.password {
                savedUsername = existing.username
                return
            }
            // 已保存过：密码变更直接更新，不再弹窗打扰。
            if CredentialStore.save(credential) {
                savedUsername = credential.username
                showToast("已更新保存的账号密码")
            }
            return
        }
        if declinedFingerprints.contains(fingerprint(credential)) { return }
        pendingSaveCredential = credential
    }

    func confirmSaveCredential() {
        guard let credential = pendingSaveCredential else { return }
        pendingSaveCredential = nil
        if CredentialStore.save(credential) {
            savedUsername = credential.username
            showToast("账号密码已保存到本机")
        } else {
            showToast("保存失败，请重试")
        }
    }

    func declineSaveCredential() {
        if let credential = pendingSaveCredential {
            declinedFingerprints.insert(fingerprint(credential))
        }
        pendingSaveCredential = nil
    }

    func clearSavedCredential() {
        CredentialStore.delete()
        savedUsername = nil
        lastAutoLoginAttemptAt = nil
        showToast("已清除保存的账号密码")
    }

    /// 自动填入账号密码；自动登录开时填入后自动点登录按钮。
    /// 护栏：有未填验证码只填不点并提示；自动点击 30 秒内只一次，
    /// 失败停留登录页不循环重试；框里是手动输入的其它账号时不覆盖不点。
    func autoFillCredential() {
        guard autoFillEnabled, let credential = CredentialStore.load() else { return }
        let now = Date()
        let mayAutoLogin = autoLoginEnabled && !autoLoginAttemptInFlight
            && (lastAutoLoginAttemptAt.map { now.timeIntervalSince($0) >= 30 } ?? true)
        if mayAutoLogin { autoLoginAttemptInFlight = true }
        guard let data = try? JSONSerialization.data(
                withJSONObject: [credential.username, credential.password, mayAutoLogin]),
              let json = String(data: data, encoding: .utf8) else {
            autoLoginAttemptInFlight = false
            return
        }
        let js = """
        (function(){
          var vals = \(json);
          function docs(root, out){
            out.push(root);
            try {
              var frames = root.querySelectorAll('iframe');
              for (var i = 0; i < frames.length; i++) {
                try { if (frames[i].contentDocument) docs(frames[i].contentDocument, out); } catch(e) {}
              }
            } catch(e) {}
            return out;
          }
          function visible(el){
            if (!el || el.disabled) return false;
            var r = el.getBoundingClientRect();
            if (r.width <= 0 || r.height <= 0) return false;
            var s = el.ownerDocument.defaultView.getComputedStyle(el);
            return s.display !== 'none' && s.visibility !== 'hidden';
          }
          function setVal(el, v){
            var setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, 'value');
            if (setter && setter.set) { setter.set.call(el, v); } else { el.value = v; }
            el.dispatchEvent(new Event('input', {bubbles:true}));
            el.dispatchEvent(new Event('change', {bubbles:true}));
          }
          function captchaField(inputs, user, pw){
            for (var i = 0; i < inputs.length; i++) {
              var el = inputs[i];
              if (el === user || el === pw || !visible(el) || el.readOnly) continue;
              var t = (el.type || 'text').toLowerCase();
              if (['text','tel','number',''].indexOf(t) < 0) continue;
              var hint = ((el.placeholder || '') + ' ' + (el.getAttribute('aria-label') || '')
                + ' ' + (el.name || '') + ' ' + (el.id || '') + ' ' + (el.title || '')).toLowerCase();
              try {
                if (el.labels && el.labels.length) hint += ' ' + (el.labels[0].textContent || '');
              } catch(e) {}
              if (hint.indexOf('验证码') >= 0 || hint.indexOf('校验码') >= 0
                  || hint.indexOf('captcha') >= 0) return el;
            }
            return null;
          }
          function loginButton(doc){
            var els = doc.querySelectorAll('button, input[type=submit], input[type=button], a, [role=button]');
            var contains = null;
            for (var i = 0; i < els.length; i++) {
              var el = els[i];
              if (!visible(el)) continue;
              if ((el.getAttribute('aria-disabled') || '') === 'true') continue;
              if (((el.className || '') + '').indexOf('disabled') >= 0) continue;
              var text = ((el.innerText || el.value || el.getAttribute('aria-label') || '') + '')
                .split(' ').join('').split('\\t').join('').split('\\n').join('').toLowerCase();
              if (['登录','登陆','立即登录','signin','login'].indexOf(text) >= 0) return el;
              if (!contains && (text.indexOf('登录') >= 0 || text.indexOf('登陆') >= 0
                  || text.indexOf('signin') >= 0)) contains = el;
            }
            return contains;
          }
          var all = docs(document, []);
          for (var d = 0; d < all.length; d++) {
            var inputs = all[d].querySelectorAll('input');
            var pw = null, pwIndex = -1;
            for (var i = 0; i < inputs.length; i++) {
              if ((inputs[i].type || '').toLowerCase() === 'password' && visible(inputs[i]) && !inputs[i].readOnly) { pw = inputs[i]; pwIndex = i; break; }
            }
            if (!pw) continue;
            var user = null;
            for (var j = 0; j < pwIndex; j++) {
              var t = (inputs[j].type || 'text').toLowerCase();
              if (['text','email','tel','number',''].indexOf(t) >= 0 && visible(inputs[j]) && !inputs[j].readOnly) user = inputs[j];
            }
            if (!user) continue;
            // 框里已有手动输入的其它账号密码：不覆盖、不自动点。
            if (pw.value && (pw.value !== vals[1]
                || (user.value && user.value.trim() !== vals[0]))) return 'manual';
            if (!user.value) setVal(user, vals[0]);
            if (!pw.value) setVal(pw, vals[1]);
            if (!vals[2]) return 'filled';
            var captcha = captchaField(inputs, user, pw);
            if (captcha && !captcha.value) return 'captcha';
            var nowMs = Date.now();
            if (window.__vwmsAutoLoginAt && nowMs - window.__vwmsAutoLoginAt < 30000) return 'throttled';
            var btn = loginButton(all[d]);
            if (btn) {
              window.__vwmsAutoLoginAt = nowMs;
              setTimeout(function(){ try { btn.click(); } catch(e) {} }, 350);
              return 'clicked';
            }
            if (pw.form) {
              window.__vwmsAutoLoginAt = nowMs;
              setTimeout(function(){
                try {
                  if (pw.form.requestSubmit) { pw.form.requestSubmit(); } else { pw.form.submit(); }
                } catch(e) {}
              }, 350);
              return 'submitted';
            }
            return 'nobutton';
          }
          return 'nofield';
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self else { return }
            if mayAutoLogin { self.autoLoginAttemptInFlight = false }
            switch result as? String {
            case "clicked", "submitted":
                self.lastAutoLoginAttemptAt = Date()
            case "captcha":
                let now = Date()
                if self.lastCaptchaToastAt.map({ now.timeIntervalSince($0) >= 30 }) ?? true {
                    self.lastCaptchaToastAt = now
                    self.showToast("请输入验证码后点登录")
                }
            default:
                break
            }
        }
    }

    private func syncState() {
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack
    }
}

// MARK: - 导航策略

extension WebViewModel: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        loadError = nil
        syncState()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        loadError = nil
        syncState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncState()
        autoFillCredential()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.autoFillCredential()
        }
        // 已保持登录时首页直接加载：兜底检测后直达启动页面（只跳一次）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.checkStartupHome()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            self?.checkStartupHome()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleFail(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleFail(error)
    }

    private func handleFail(_ error: Error) {
        syncState()
        let ns = error as NSError
        // -999 是被新导航取消的正常情况，不报错。
        if ns.code == NSURLErrorCancelled { return }
        if webView.url == nil || !webView.isLoading {
            loadError = "页面加载失败（\(ns.localizedDescription)），检查网络后点刷新重试。"
        }
    }

    /// 返回 true 表示已处理，调用方 cancel。
    /// 桥接 scheme（jsbridge 等）和 javascript 静默拦截不弹窗；
    /// tel/mailto/sms 只认用户点击；用户点出的站外链接先确认；
    /// 自动跳转/表单提交的 https 放行（登录统一认证跳转不能拦）。
    private func handleSpecialNavigation(_ url: URL, isMainFrame: Bool,
                                         navigationType: WKNavigationType) -> Bool {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "about" || scheme == "blob" || scheme == "data" {
            return false
        }
        if scheme == "javascript" || scheme.hasSuffix("bridge") {
            return true
        }
        if ["tel", "mailto", "sms"].contains(scheme) {
            if navigationType == .linkActivated {
                UIApplication.shared.open(url)
            }
            return true
        }
        if scheme == "http" || scheme == "https" {
            let host = (url.host ?? "").lowercased()
            let ownSite = host == "saicmotor.com" || host.hasSuffix(".saicmotor.com")
            if !ownSite && isMainFrame && navigationType == .linkActivated {
                pendingExternalURL = url
                return true
            }
            return false
        }
        // 未知 scheme（跳其它 App）：用户点出来的先确认，自动触发的静默拦下。
        if navigationType == .linkActivated {
            pendingExternalURL = url
        }
        return true
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        if handleSpecialNavigation(url, isMainFrame: isMainFrame,
                                   navigationType: navigationAction.navigationType) {
            decisionHandler(.cancel)
            return
        }
        if navigationAction.targetFrame == nil {
            webView.load(URLRequest(url: url))
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        if handleSpecialNavigation(url, isMainFrame: true,
                                   navigationType: navigationAction.navigationType) {
            return nil
        }
        if url.scheme == "http" || url.scheme == "https" {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    // 网页自己调相机（系统内扫描）时，只给上汽域名授权。
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        let host = origin.host.lowercased()
        if host == "saicmotor.com" || host.hasSuffix(".saicmotor.com") {
            decisionHandler(.grant)
        } else {
            decisionHandler(.deny)
        }
    }

    // 网页 JS 弹窗：用系统弹窗呈现，不然网页确认框点了没反应。
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        presentAlert(title: nil, message: message, actions: [
            UIAlertAction(title: "好", style: .default) { _ in completionHandler() }
        ])
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        presentAlert(title: nil, message: message, actions: [
            UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) },
            UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) }
        ])
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let alert = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        alert.addTextField { $0.text = defaultText }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
            completionHandler(alert.textFields?.first?.text)
        })
        present(alert)
    }

    private func presentAlert(title: String?, message: String, actions: [UIAlertAction]) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        actions.forEach { alert.addAction($0) }
        present(alert)
    }

    private func present(_ alert: UIAlertController) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              var top = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else {
            return
        }
        while let presented = top.presentedViewController { top = presented }
        top.present(alert, animated: true)
    }
}


extension WebViewModel: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        // 只接收上汽域名页面发来的消息，防止其它页面套取/写入凭据。
        let host = message.frameInfo.securityOrigin.host.lowercased()
        guard host == "saicmotor.com" || host.hasSuffix(".saicmotor.com") else { return }
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if type == "loginReady" {
                self.autoFillCredential()
            } else if type == "homeReady" {
                if message.frameInfo.isMainFrame { self.handleHomeReady() }
            } else if type == "credential",
                      let username = body["username"] as? String,
                      let password = body["password"] as? String,
                      !username.isEmpty, !password.isEmpty {
                self.handleCapturedCredential(SavedCredential(username: username, password: password))
            }
        }
    }
}

struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

// MARK: - 原生扫码

final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScan: ((String) -> Void)?
    var onCancel: (() -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "vwms.scanner.session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var device: AVCaptureDevice?
    private var delivered = false
    private let torchButton = UIButton(type: .system)
    private let hintLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        setupControls()
        checkPermission()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [session] in
            if session.isRunning { session.stopRunning() }
        }
        setTorch(on: false)
    }

    private func setupControls() {
        let cancel = UIButton(type: .system)
        cancel.setTitle("取消", for: .normal)
        cancel.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        cancel.setTitleColor(.white, for: .normal)
        cancel.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        cancel.layer.cornerRadius = 20
        cancel.translatesAutoresizingMaskIntoConstraints = false
        cancel.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)
        view.addSubview(cancel)

        torchButton.setTitle("手电筒", for: .normal)
        torchButton.titleLabel?.font = .systemFont(ofSize: 17, weight: .semibold)
        torchButton.setTitleColor(.white, for: .normal)
        torchButton.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        torchButton.layer.cornerRadius = 20
        torchButton.translatesAutoresizingMaskIntoConstraints = false
        torchButton.addTarget(self, action: #selector(torchTapped), for: .touchUpInside)
        view.addSubview(torchButton)

        hintLabel.text = "对准车架号条码或二维码，扫到自动填入后6位"
        hintLabel.textColor = .white
        hintLabel.font = .systemFont(ofSize: 15, weight: .medium)
        hintLabel.textAlignment = .center
        hintLabel.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        hintLabel.layer.cornerRadius = 14
        hintLabel.clipsToBounds = true
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hintLabel)

        let frameView = UIView()
        frameView.layer.borderColor = UIColor.systemGreen.cgColor
        frameView.layer.borderWidth = 2.5
        frameView.layer.cornerRadius = 16
        frameView.isUserInteractionEnabled = false
        frameView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(frameView)

        NSLayoutConstraint.activate([
            cancel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            cancel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            cancel.widthAnchor.constraint(equalToConstant: 76),
            cancel.heightAnchor.constraint(equalToConstant: 40),
            torchButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
            torchButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 12),
            torchButton.widthAnchor.constraint(equalToConstant: 96),
            torchButton.heightAnchor.constraint(equalToConstant: 40),
            frameView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            frameView.centerYAnchor.constraint(equalTo: view.centerYAnchor, constant: -30),
            frameView.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.86),
            frameView.heightAnchor.constraint(equalToConstant: 210),
            hintLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            hintLabel.topAnchor.constraint(equalTo: frameView.bottomAnchor, constant: 18),
            hintLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.92),
            hintLabel.heightAnchor.constraint(equalToConstant: 36)
        ])
    }

    private func checkPermission() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.showDenied()
                    }
                }
            }
        default:
            showDenied()
        }
    }

    private func showDenied() {
        hintLabel.text = "相机权限未打开：设置 → 上汽仓储 → 相机"
    }

    private func configureSession() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video)
            guard let device,
                  let input = try? AVCaptureDeviceInput(device: device),
                  self.session.canAddInput(input) else {
                DispatchQueue.main.async { self.hintLabel.text = "相机打开失败，返回重试" }
                return
            }
            self.device = device
            self.session.beginConfiguration()
            self.session.sessionPreset = .high
            self.session.addInput(input)
            let output = AVCaptureMetadataOutput()
            if self.session.canAddOutput(output) {
                self.session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                let wanted: [AVMetadataObject.ObjectType] = [
                    .qr, .ean13, .ean8, .code128, .code39, .code93,
                    .upce, .pdf417, .aztec, .dataMatrix, .itf14, .interleaved2of5
                ]
                output.metadataObjectTypes = wanted.filter { output.availableMetadataObjectTypes.contains($0) }
            }
            self.session.commitConfiguration()

            // 连续自动对焦/曝光，贴近标签也能快速对上。
            if (try? device.lockForConfiguration()) != nil {
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
                device.unlockForConfiguration()
            }

            DispatchQueue.main.async {
                let layer = AVCaptureVideoPreviewLayer(session: self.session)
                layer.videoGravity = .resizeAspectFill
                layer.frame = self.view.bounds
                if let connection = layer.connection, connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
                self.view.layer.insertSublayer(layer, at: 0)
                self.previewLayer = layer
            }
            self.session.startRunning()
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !delivered else { return }
        for object in metadataObjects {
            guard let readable = object as? AVMetadataMachineReadableCodeObject,
                  let value = readable.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { continue }
            delivered = true
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            sessionQueue.async { [session] in
                if session.isRunning { session.stopRunning() }
            }
            onScan?(value)
            return
        }
    }

    @objc private func cancelTapped() {
        onCancel?()
    }

    @objc private func torchTapped() {
        guard let device, device.hasTorch else { return }
        let turnOn = device.torchMode != .on
        setTorch(on: turnOn)
        torchButton.setTitle(turnOn ? "关手电筒" : "手电筒", for: .normal)
    }

    private func setTorch(on: Bool) {
        guard let device, device.hasTorch,
              (try? device.lockForConfiguration()) != nil else { return }
        device.torchMode = on ? .on : .off
        device.unlockForConfiguration()
    }
}

struct ScannerView: UIViewControllerRepresentable {
    var onScan: (String) -> Void
    var onCancel: () -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        let vc = ScannerViewController()
        vc.onScan = onScan
        vc.onCancel = onCancel
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}
}

// MARK: - 主界面

struct ContentView: View {
    @StateObject private var model = WebViewModel()
    @State private var showingScanner = false
    @State private var showingAccount = false
    @State private var showingQuick = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            ZStack(alignment: .bottomTrailing) {
                WebViewContainer(webView: model.webView)
                if let error = model.loadError {
                    errorOverlay(error)
                }
                scanButton
            }
        }
        .overlay(alignment: .top) {
            if model.isLoading {
                ProgressView()
                    .progressViewStyle(.linear)
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.78), in: Capsule())
                    .padding(.bottom, 96)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.toast)
        .fullScreenCover(isPresented: $showingScanner) {
            ScannerView(
                onScan: { value in
                    showingScanner = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        model.fillScannedValue(value)
                    }
                },
                onCancel: { showingScanner = false }
            )
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showingAccount) {
            accountSheet
        }
        .sheet(isPresented: $showingQuick) {
            quickSheet
        }
        .alert("保存账号密码到本机？",
               isPresented: Binding(
                   get: { model.pendingSaveCredential != nil },
                   set: { if !$0 { model.declineSaveCredential() } }
               )) {
            Button("不保存", role: .cancel) { model.declineSaveCredential() }
            Button("保存") { model.confirmSaveCredential() }
        } message: {
            Text("账号 \(model.pendingSaveCredential?.username ?? "") 的密码将加密保存在本机钥匙串，下次打开软件自动填入并登录，不会上传。")
        }
        .alert("打开外部链接？",
               isPresented: Binding(
                   get: { model.pendingExternalURL != nil },
                   set: { if !$0 { model.pendingExternalURL = nil } }
               )) {
            Button("取消", role: .cancel) { model.pendingExternalURL = nil }
            Button("打开") {
                if let url = model.pendingExternalURL {
                    if url.scheme == "http" || url.scheme == "https" {
                        model.webView.load(URLRequest(url: url))
                    } else {
                        UIApplication.shared.open(url)
                    }
                }
                model.pendingExternalURL = nil
            }
        } message: {
            Text(model.pendingExternalURL?.absoluteString ?? "")
        }
    }


    /// 常用直达：一级模块 → 二级子项（按 Ws 截图的菜单结构）。
    private static let quickShortcuts: [(parent: String, child: String, icon: String)] = [
        ("入库管理", "入库扫描", "tray.and.arrow.down.fill"),
        ("出库管理", "出库扫描", "tray.and.arrow.up.fill"),
        ("库存管理", "库存查询", "magnifyingglass"),
        ("下线管理", "下线扫描", "barcode.viewfinder"),
        ("入库管理", "入库检查", "checkmark.shield.fill"),
        ("出库管理", "出库PDI检查", "checklist")
    ]

    private var quickSheet: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(Self.quickShortcuts, id: \.child) { item in
                        Button {
                            showingQuick = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                model.quickNavigate(parent: item.parent, child: item.child)
                            }
                        } label: {
                            Label(item.child, systemImage: item.icon)
                                .font(.body.weight(.medium))
                        }
                        .disabled(model.isQuickNavigating)
                    }
                } footer: {
                    Text("自动点进对应页面；找不到入口时会提示手动点。提交确认仍由你自己点。")
                }
            }
            .navigationTitle("快捷")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingQuick = false }
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var accountSheet: some View {
        NavigationStack {
            Form {
                Section("已保存账号") {
                    if let username = model.savedUsername {
                        LabeledContent("账号", value: username)
                        Text("密码已加密保存在本机钥匙串，不显示明文。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("还没有保存账号。手动登录一次，点登录时会提示保存。")
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Picker("启动页面", selection: $model.startupPage) {
                        ForEach(StartupPage.allCases) { page in
                            Text(page.label).tag(page)
                        }
                    }
                } footer: {
                    Text("打开软件登录后自动进入所选页面，只跳一次，手动返回首页不会再被拽回去。改完下次打开软件生效。")
                }
                Section {
                    Toggle("自动填充账号密码", isOn: $model.autoFillEnabled)
                    Toggle("自动登录", isOn: $model.autoLoginEnabled)
                        .disabled(!model.autoFillEnabled)
                } footer: {
                    Text("打开软件到登录页自动填入并点登录；有验证码时只填账号密码，输完验证码自己点登录。")
                }
                if model.savedUsername != nil {
                    Section {
                        Button("清除已保存账号密码", role: .destructive) {
                            model.clearSavedCredential()
                        }
                    }
                }
            }
            .navigationTitle("账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showingAccount = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Button {
                model.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .frame(width: 40, height: 40)
            }
            .disabled(!model.canGoBack)
            .opacity(model.canGoBack ? 1 : 0.3)

            Button {
                model.reload()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 40, height: 40)
            }

            Text("上汽仓储")
                .font(.headline)
                .lineLimit(1)
                .padding(.leading, 2)

            Spacer()

            Button {
                showingQuick = true
            } label: {
                Label("快捷", systemImage: "bolt.fill")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 6)
                    .frame(height: 36)
            }
            .disabled(model.isQuickNavigating)

            Button {
                showingAccount = true
            } label: {
                Label("账号", systemImage: "person.crop.circle")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 6)
                    .frame(height: 36)
            }

            Button {
                startScan()
            } label: {
                Label("扫码", systemImage: "barcode.viewfinder")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 6)
                    .frame(height: 36)
            }
        }
        .padding(.horizontal, 6)
        .background(Color(.systemBackground))
        .overlay(alignment: .bottom) { Divider() }
    }

    private var scanButton: some View {
        Button {
            startScan()
        } label: {
            Label("扫码", systemImage: "barcode.viewfinder")
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.horizontal, 22)
                .frame(height: 54)
                .background(Color.blue, in: Capsule())
                .shadow(color: .black.opacity(0.3), radius: 8, y: 3)
        }
        .padding(.trailing, 18)
        .padding(.bottom, 26)
    }

    private func startScan() {
        model.markFocusedInput()
        showingScanner = true
    }

    private func errorOverlay(_ error: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(error)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("重新加载") { model.reload() }
                .buttonStyle(.borderedProminent)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }
}
