import SwiftUI
import WebKit
import AVFoundation
import UIKit

// MARK: - 网页模型

final class WebViewModel: NSObject, ObservableObject {
    static let homeURL = URL(string: "https://vwms-pv.saicmotor.com/mobile/")!

    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var loadError: String?
    @Published var toast: String?
    @Published var pendingExternalURL: URL?

    let webView: WKWebView
    private var toastTask: Task<Void, Never>?

    override init() {
        let config = WKWebViewConfiguration()
        // 默认数据存储：Cookie 持久化，登录一次后保持登录。
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = true
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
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

    /// 把扫码结果填入网页输入框：优先扫码前聚焦的，其次当前聚焦的，
    /// 再找第一个可见文本输入框。只填值、触发 input/change，
    /// 绝不自动点提交/确认，入库出库由用户自己确认。
    func fillScannedValue(_ value: String) {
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

        hintLabel.text = "对准车架号条码或二维码，扫到自动填入"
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
                .padding(.leading, 4)

            Spacer()

            Button {
                startScan()
            } label: {
                Label("扫码", systemImage: "barcode.viewfinder")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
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
