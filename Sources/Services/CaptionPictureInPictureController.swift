import AVFoundation
import AVKit
import QuartzCore
import UIKit
/// 字幕画中画：把最新字幕渲染成视频帧，经 AVSampleBufferDisplayLayer 送入系统画中画窗口。
/// 优先使用视频通话内容源（窗口支持双指缩放），系统拒绝时自动退回样本缓冲内容源。
/// 受系统限制，无法“启动即进入画中画”，需用户点击触发。
@MainActor
final class CaptionPictureInPictureController: NSObject {

    private enum StartStage: Equatable {
        case idle, waitingForAvailability, starting
    }

    private struct CaptionFrame: Equatable {
        let original: String
        let translated: String?
    }

    private var isActive = false
    private var startStage = StartStage.idle
    var isRequested: Bool {
        isActive || startStage != .idle || shapeRestartTask != nil
    }

    /// 进入/退出画中画时回调
    var onStateChange: ((Bool) -> Void)?

    /// 原文字号 / 译文字号缩放倍率（由设置注入，建议范围 0.6–1.6）
    var fontScaleProvider: (@MainActor () -> (original: CGFloat, translated: CGFloat))?

    /// 画中画窗口形状（默认 / 长条）
    var shape: PiPShape = .standard {
        didSet {
            guard shape != oldValue else { return }
            let shouldRestart = isRequested
            stop()
            guard shouldRestart else { return }
            shapeRestartTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, !Task.isCancelled else { return }
                self.shapeRestartTask = nil
                _ = self.start()
            }
        }
    }

    private let displayView = PiPDisplayView()
    private let captionRenderer = PiPCaptionRenderer()
    private var renderRetry: Task<Void, Never>?
    private var displayLayer: AVSampleBufferDisplayLayer { displayView.displayLayer }
    /// 视频通话内容控制器：系统按它呈现的窗口支持双指缩放（iPad）
    private var videoCallViewController: AVPictureInPictureVideoCallViewController?
    /// 优先用视频通话内容源以获得可缩放的画中画窗口；系统拒绝时退回样本缓冲内容源
    private var prefersVideoCallSource = true
    private var pipController: AVPictureInPictureController?
    private var hostView: UIView?
    private var lastContent: CaptionFrame?
    private var renderedContent: CaptionFrame?
    /// 相对时间基准，用于给样本缓冲打时间戳
    private let playbackAnchor = CACurrentMediaTime()
    private var startTimeoutTask: Task<Void, Never>?
    private var shapeRestartTask: Task<Void, Never>?
    private var possibleObservation: NSKeyValueObservation?

    override init() {
        super.init()
        displayView.backgroundColor = .clear
        displayLayer.videoGravity = .resizeAspect
        // 样本缓冲显示层需要时间基准才能按时渲染，否则画中画里会是黑屏
        var timebase: CMTimebase?
        _ = CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &timebase
        )
        if let timebase {
            displayLayer.controlTimebase = timebase
            _ = CMTimebaseSetTime(timebase, time: .zero)
            _ = CMTimebaseSetRate(timebase, rate: 1.0)
        }
    }

    /// 内容源必须在宿主视图加入窗口后再创建，否则 iPhone 上可能永远无法进入画中画
    private func ensureController() {
        guard pipController == nil, let hostView else { return }
        let source: AVPictureInPictureController.ContentSource
        if prefersVideoCallSource {
            let contentViewController = PiPCaptionVideoCallViewController()
            // 内容尺寸决定画中画窗口的宽高比
            contentViewController.preferredContentSize = shape.renderSize
            contentViewController.view.backgroundColor = .clear
            // 先给内容视图一个有效尺寸，保证首帧样本缓冲有可渲染区域
            contentViewController.view.frame = CGRect(origin: .zero, size: shape.renderSize)
            displayView.removeFromSuperview()
            displayView.autoresizingMask = []
            displayView.frame = contentViewController.view.bounds
            contentViewController.view.addSubview(displayView)
            contentViewController.onLayout = { [weak self, weak contentViewController] in
                guard let self, let contentViewController else { return }
                self.displayView.frame = contentViewController.view.bounds
            }
            videoCallViewController = contentViewController
            source = AVPictureInPictureController.ContentSource(
                activeVideoCallSourceView: hostView,
                contentViewController: contentViewController
            )
        } else {
            displayView.removeFromSuperview()
            displayView.frame = hostView.bounds
            hostView.addSubview(displayView)
            source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
        }
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        if !prefersVideoCallSource {
            controller.requiresLinearPlayback = true
        }
        pipController = controller

        // iPhone 上画中画允许启动的时机由系统异步决定，不能刚创建就强行启动
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self, weak controller] _, _ in
            Task { @MainActor [weak self, weak controller] in
                guard let self, let controller, controller.isPictureInPicturePossible else { return }
                self.startWhenAvailable(controller)
            }
        }
    }

    static var isSupported: Bool {
        AVPictureInPictureController.isPictureInPictureSupported()
    }

    /// 在字幕页可见时准备控制器和首帧，系统可以提前判断画中画是否可用。
    func prepare() {
        guard Self.isSupported, UIApplication.shared.applicationState == .active, pipController == nil else { return }
        attachToWindow()
        ensureController()
        guard pipController != nil else { return }
        renderLatestIfNeeded()
    }

    /// 进入画中画；返回是否成功发起。
    @discardableResult
    func start() -> Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        if isRequested || pipController?.isPictureInPictureActive == true { return true }
        prepare()
        guard let pipController else { return false }
        renderLatestIfNeeded()

        startStage = .waitingForAvailability
        if pipController.isPictureInPicturePossible {
            startWhenAvailable(pipController)
        } else {
            let wait: Duration = prefersVideoCallSource && UIDevice.current.userInterfaceIdiom != .pad
                ? .milliseconds(850) : .milliseconds(1500)
            startTimeoutTask = Task { [weak self, weak pipController] in
                try? await Task.sleep(for: wait)
                guard let self, let pipController, !Task.isCancelled else { return }
                guard self.pipController === pipController, self.startStage == .waitingForAvailability else { return }
                if pipController.isPictureInPicturePossible, UIApplication.shared.applicationState == .active {
                    self.startWhenAvailable(pipController)
                } else {
                    self.recoverFromStartFailure()
                }
            }
        }
        return true
    }

    private func startWhenAvailable(_ controller: AVPictureInPictureController) {
        guard pipController === controller, startStage == .waitingForAvailability,
              UIApplication.shared.applicationState == .active, controller.isPictureInPicturePossible else { return }
        cancelStartTimeout()
        startStage = .starting
        // 系统在启动途中切后台时可能缺少结束回调，不能永久卡在 starting。
        startTimeoutTask = Task { @MainActor [weak self, weak controller] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, let controller, !Task.isCancelled,
                  self.pipController === controller, self.startStage == .starting else { return }
            if controller.isPictureInPictureActive {
                self.confirmStart()
            } else {
                controller.delegate = nil
                controller.stopPictureInPicture()
                self.recoverFromStartFailure()
            }
        }
        controller.startPictureInPicture()
    }

    private func recoverFromStartFailure() {
        if prefersVideoCallSource {
            prefersVideoCallSource = false
            teardownController()
            if start() { return }
        }
        finishStop(requestSystemStop: false)
    }

    private func cancelStartTimeout() {
        startTimeoutTask?.cancel()
        startTimeoutTask = nil
    }

    func stop() {
        finishStop(requestSystemStop: true)
    }

    private func finishStop(requestSystemStop: Bool) {
        shapeRestartTask?.cancel()
        shapeRestartTask = nil
        pipController?.delegate = nil
        if requestSystemStop, isActive || startStage == .starting {
            pipController?.stopPictureInPicture()
        }
        teardownController()
        // 下次手动开启时优先使用可缩放的内容源。
        prefersVideoCallSource = true
        hostView?.removeFromSuperview()
        hostView = nil
        setActive(false)
    }

    private func setActive(_ active: Bool) {
        guard active != isActive else { return }
        isActive = active
        onStateChange?(active)
    }

    private func teardownController() {
        cancelStartTimeout()
        startStage = .idle
        possibleObservation?.invalidate()
        possibleObservation = nil
        pipController?.delegate = nil
        pipController = nil
        renderRetry?.cancel()
        renderRetry = nil
        renderedContent = nil
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        captionRenderer.reset()
        displayView.removeFromSuperview()
        videoCallViewController = nil
    }

    func update(original: String, translated: String?) {
        lastContent = CaptionFrame(original: original, translated: translated)
        if isActive { renderLatestIfNeeded() }
    }

    /// 字号变化时强制重绘。
    func refresh() {
        guard isActive else { return }
        renderedContent = nil
        renderLatestIfNeeded()
    }

    private func renderLatestIfNeeded(allowsRetry: Bool = true) {
        let content = lastContent ?? CaptionFrame(original: "Cueweft", translated: nil)
        if displayLayer.status == .failed {
            displayLayer.flush()
            renderedContent = nil
        }
        guard renderedContent != content else { return }
        updateDisplayLayout(for: shape.renderSize)
        let scales = fontScaleProvider?() ?? (original: 1, translated: 1)
        guard let sampleBuffer = autoreleasepool(invoking: {
            captionRenderer.frame(
                original: content.original,
                translated: content.translated,
                shape: shape,
                scales: scales,
                elapsed: CACurrentMediaTime() - playbackAnchor
            )
        }) else {
            // 池已满时只补绘最新一帧，同一时刻最多等待一次。
            guard allowsRetry, isActive, renderRetry == nil else { return }
            renderRetry = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                self.renderRetry = nil
                self.renderLatestIfNeeded(allowsRetry: false)
            }
            return
        }
        // 实时字幕不需要等待时间戳，立即显示最新一帧
        CMSetAttachment(
            sampleBuffer,
            key: kCMSampleAttachmentKey_DisplayImmediately,
            value: kCFBooleanTrue,
            attachmentMode: kCMAttachmentMode_ShouldPropagate
        )
        displayLayer.enqueue(sampleBuffer)
        renderedContent = content
    }

    /// 视频通话内容源由系统铺满窗口；样本缓冲内容源需要按视频宽高比在宿主视图内居中
    private func updateDisplayLayout(for videoSize: CGSize) {
        if prefersVideoCallSource {
            if let contentView = videoCallViewController?.view,
               contentView.bounds.width > 0, contentView.bounds.height > 0 {
                displayView.frame = contentView.bounds
            }
            return
        }
        guard let hostView else { return }
        let bounds = hostView.bounds
        guard bounds.width > 0, bounds.height > 0,
              videoSize.width > 0, videoSize.height > 0 else { return }
        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let fitted = CGSize(width: videoSize.width * scale, height: videoSize.height * scale)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayView.frame = CGRect(
            x: (bounds.width - fitted.width) / 2,
            y: (bounds.height - fitted.height) / 2,
            width: fitted.width,
            height: fitted.height
        )
        CATransaction.commit()
    }

    private func attachToWindow() {
        if hostView == nil {
            let windows = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
            guard let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first else { return }
            // 用整窗大小的透明宿主作为画中画动画的起始/恢复位置
            let host = UIView(frame: window.bounds)
            host.isUserInteractionEnabled = false
            host.backgroundColor = .clear
            window.insertSubview(host, at: 0)
            hostView = host
        }
    }
}

/// 画中画内容视图：图层直接使用 AVSampleBufferDisplayLayer
private final class PiPDisplayView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}

/// 视频通话式画中画的内容控制器：布局变化时把显示层铺满，窗口缩放后内容跟着适配
private final class PiPCaptionVideoCallViewController: AVPictureInPictureVideoCallViewController {
    var onLayout: (@MainActor () -> Void)?

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        onLayout?()
    }
}

// MARK: - AVPictureInPictureSampleBufferPlaybackDelegate

extension CaptionPictureInPictureController: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {}

    func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        // 返回有限时长而不是 positiveInfinity，避免系统在画中画窗口标注「直播」
        CMTimeRange(start: .zero, duration: CMTime(seconds: 86_400, preferredTimescale: 600))
    }

    func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime
    ) async {}
}

// MARK: - AVPictureInPictureControllerDelegate

extension CaptionPictureInPictureController: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard pipController === controller else { return }
        confirmStart()
    }

    private func confirmStart() {
        cancelStartTimeout()
        startStage = .idle
        setActive(true)
        refresh()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard pipController === controller else { return }
        finishStop(requestSystemStop: false)
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor [weak self, weak controller] in
            guard let self, let controller, self.pipController === controller,
                  self.startStage == .starting, !self.isActive else { return }
            self.recoverFromStartFailure()
        }
    }
}
