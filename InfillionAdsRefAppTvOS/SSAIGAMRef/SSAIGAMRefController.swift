import AVKit
import GoogleInteractiveMediaAds
import TruexAdRendererFramework
import UIKit

class SSAIGAMRefController: UIViewController {

    private static let contentSourceID = "2494472"
    private static let videoID = "truex-content22-4k"
    private static let seekOffset = 0.1

    private let player = AVPlayer()
    private var playerViewController: AVPlayerViewController!

    private var adsLoader: IMAAdsLoader!
    private var streamManager: IMAStreamManager?
    private var videoDisplay: IMAAVPlayerVideoDisplay?
    private var adDisplayContainer: IMAAdDisplayContainer!
    private var adContainerView: UIView!
    private var streamRequested = false
    private var isPlayingAd = false
    private var isPresentingInfillionAd = false
    private var truexAdRenderer: TruexAdRenderer?
    private var didReceiveInfillionCredit = false
    private var lastInfillionAdEndTime: Double?
    private var timeObserverToken: Any?

    @IBOutlet private var spinner: UIActivityIndicatorView!

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        setUpPlayerViewController()
        setUpAdContainer()
        setUpAdsLoader()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !streamRequested {
            streamRequested = true
            requestStream()
            present(playerViewController, animated: false)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        
        guard isMovingFromParent || isBeingDismissed else { return }
        tearDownInfillionAd()
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        streamManager?.destroy()
        streamManager = nil
        videoDisplay = nil
        adDisplayContainer = nil
    }

    // MARK: - Setup

    private func setUpPlayerViewController() {
        playerViewController = AVPlayerViewController()
        playerViewController.player = player
        playerViewController.delegate = self

        videoDisplay = IMAAVPlayerVideoDisplay(avPlayer: player)
    }

    private func setUpAdContainer() {
        adContainerView = UIView()
        view.addSubview(adContainerView)
        adContainerView.frame = view.bounds
        adContainerView.isHidden = true
        adDisplayContainer = IMAAdDisplayContainer(
            adContainer: adContainerView, viewController: self)
    }

    private func setUpAdsLoader() {
        let settings = IMASettings()
        settings.enableBackgroundPlayback = true
        adsLoader = IMAAdsLoader(settings: settings)
        adsLoader.delegate = self
    }

    private func requestStream() {
        let request = IMAVODStreamRequest(
            contentSourceID: Self.contentSourceID,
            videoID: Self.videoID,
            adDisplayContainer: adDisplayContainer,
            videoDisplay: videoDisplay!,
            userContext: nil
        )
        adsLoader.requestStream(with: request)
    }

    private func tearDownInfillionAd() {
        truexAdRenderer?.stop()
        truexAdRenderer = nil
        isPresentingInfillionAd = false
    }

    // MARK: - Ad Handling

    private func handleAdStarted(_ event: IMAAdEvent) {
        guard !isPresentingInfillionAd else { return }
        guard let ad = event.ad else { return }

        // Try to extract Infillion ad parameters via trafficking parameters or companion ads
        guard let params = infillionAdParams(from: ad) else { return }

        // Calculate end time for placeholder ad (for no-credit fallback)
        let currentStreamSeconds = CMTimeGetSeconds(player.currentTime())
        let duration = ad.duration
        if currentStreamSeconds.isFinite, duration.isFinite, duration > 0 {
            lastInfillionAdEndTime = currentStreamSeconds + duration
        } else {
            lastInfillionAdEndTime = nil
        }

        startInfillionAd(params: params)
    }

    /// Extracts Infillion (TrueX/IDVx) ad parameters from an IMA ad.
    /// Tries trafficking parameters first, then falls back to companion ads.
    private func infillionAdParams(from ad: IMAAd) -> [String: Any]? {
        let infillionSystems: Set<String> = ["truex", "idvx"]

        // Method 1: Check ad system + trafficking parameters
        if infillionSystems.contains(ad.adSystem.lowercased()) {
            if let data = ad.traffickingParameters.data(using: .utf8),
               let params = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                print("[SSAIGAMRef] Found Infillion ad via trafficking parameters (adSystem=\(ad.adSystem))")
                return params
            }
            print("[SSAIGAMRef] adSystem=\(ad.adSystem) but unable to parse trafficking parameters")
        }

        // Method 2: Check companion ads for Infillion companion
        for companion in ad.companionAds {
            guard let apiFramework = companion.apiFramework,
                  infillionSystems.contains(apiFramework.lowercased()) else { continue }

            guard let resourceValue = companion.resourceValue,
                  let base64String = resourceValue.components(separatedBy: "base64,").last,
                  let decodedData = Data(base64Encoded: base64String,
                                         options: .ignoreUnknownCharacters),
                  let params = try? JSONSerialization.jsonObject(with: decodedData) as? [String: Any] else {
                print("[SSAIGAMRef] Found Infillion companion ad but unable to parse resourceValue")
                continue
            }
            print("[SSAIGAMRef] Found Infillion ad via companion (apiFramework=\(apiFramework))")
            return params
        }

        return nil
    }

    private func startInfillionAd(params: [String: Any]) {
        guard truexAdRenderer == nil else { return }

        isPresentingInfillionAd = true
        didReceiveInfillionCredit = false

        player.pause()

        truexAdRenderer = TruexAdRenderer(adParameters: params as NSDictionary, delegate: self)
        truexAdRenderer?.start(playerViewController)
    }

    private func finishInfillionAd(earnedCredit: Bool) {
        tearDownInfillionAd()

        if earnedCredit {
            skipCurrentAdBreak()
            player.play()
        } else if let lastInfillionAdEndTime {
            // Seek to near end of placeholder so fallback ads play
            let target = CMTime(seconds: max(0, floor(lastInfillionAdEndTime) - Self.seekOffset), preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                self?.player.play()
            }
        } else {
            player.play()
        }

        lastInfillionAdEndTime = nil
    }

    private func skipCurrentAdBreak() {
        guard let cuepoints = streamManager?.cuepoints as? [IMACuepoint] else { return }
        let streamSeconds = CMTimeGetSeconds(player.currentTime())
        let tolerance = 1.0
        guard let cuepoint = cuepoints.first(where: { $0.startTime - tolerance <= streamSeconds && streamSeconds < $0.endTime }) else {
            return
        }
        let target = CMTime(seconds: cuepoint.endTime + Self.seekOffset, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

// MARK: - AVPlayerViewControllerDelegate

extension SSAIGAMRefController: AVPlayerViewControllerDelegate {
    func playerViewController(_ playerViewController: AVPlayerViewController,
                              timeToSeekAfterUserNavigatedFrom oldTime: CMTime,
                              to targetTime: CMTime) -> CMTime {
        guard let streamManager else { return targetTime }
        let targetSeconds = CMTimeGetSeconds(targetTime)

        // Snap to first unplayed cuepoint before target
        if let cuepoint = (streamManager.cuepoints as? [IMACuepoint])?
            .filter({ !$0.isPlayed && $0.startTime <= targetSeconds })
            .min(by: { $0.startTime < $1.startTime }) {
            return CMTime(seconds: cuepoint.startTime, preferredTimescale: 600)
        }

        return targetTime
    }

    func playerViewControllerDidEndDismissalTransition(_ playerViewController: AVPlayerViewController) {
        // User pressed Menu to dismiss player; return to home screen
        guard navigationController?.topViewController === self else { return }
        navigationController?.popViewController(animated: true)
    }
}

// MARK: - IMAAdsLoaderDelegate

extension SSAIGAMRefController: IMAAdsLoaderDelegate {
    func adsLoader(_ loader: IMAAdsLoader, adsLoadedWith adsLoadedData: IMAAdsLoadedData) {
        streamManager = adsLoadedData.streamManager
        streamManager?.delegate = self
        streamManager?.initialize(with: nil)
        print("[SSAIGAMRef] Stream loaded successfully")

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self,
                  let streamManager = self.streamManager,
                  !self.isPlayingAd else { return }
            let streamSeconds = CMTimeGetSeconds(time)

            // Skip past already-played ad breaks during normal playback
            if let cuepoint = (streamManager.cuepoints as? [IMACuepoint])?
                .first(where: { $0.isPlayed && $0.startTime <= streamSeconds && streamSeconds < $0.endTime }) {
                let target = CMTime(seconds: cuepoint.endTime + Self.seekOffset, preferredTimescale: 600)
                self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }

        spinner.stopAnimating()
    }

    func adsLoader(_ loader: IMAAdsLoader, failedWith adErrorData: IMAAdLoadingErrorData) {
        print("[SSAIGAMRef] Stream failed to load: \(adErrorData.adError.message ?? "unknown error")")
        spinner.stopAnimating()
    }
}

// MARK: - IMAStreamManagerDelegate

extension SSAIGAMRefController: IMAStreamManagerDelegate {
    func streamManager(_ streamManager: IMAStreamManager, didReceive event: IMAAdEvent) {
        switch event.type {
        case .AD_BREAK_STARTED:
            print("[SSAIGAMRef] AD_BREAK_STARTED at stream time \(CMTimeGetSeconds(player.currentTime()))")
            isPlayingAd = true
            playerViewController.requiresLinearPlayback = true
        case .AD_BREAK_ENDED:
            print("[SSAIGAMRef] AD_BREAK_ENDED at stream time \(CMTimeGetSeconds(player.currentTime()))")
            isPlayingAd = false
            playerViewController.requiresLinearPlayback = false
        case .STARTED:
            print("[SSAIGAMRef] STARTED at stream time \(CMTimeGetSeconds(player.currentTime()))")
            handleAdStarted(event)
        default:
            break
        }
    }

    func streamManager(_ streamManager: IMAStreamManager, didReceive error: IMAAdError) {
        print("[SSAIGAMRef] Ad error: \(error.message ?? "unknown error")")
    }

    func streamManager(_ streamManager: IMAStreamManager, didUpdate cuepoints: [IMACuepoint]) {
        let ranges = cuepoints.map { cuepoint in
            AVInterstitialTimeRange(timeRange: CMTimeRange(
                start: CMTime(seconds: cuepoint.startTime, preferredTimescale: 600),
                duration: CMTime(seconds: cuepoint.endTime - cuepoint.startTime, preferredTimescale: 600)
            ))
        }
        player.currentItem?.interstitialTimeRanges = ranges
    }
}

// MARK: - TruexAdRendererDelegate

extension SSAIGAMRefController: TruexAdRendererDelegate {
    func onAdCompleted(_ timeSpent: TimeInterval) {
        print("[SSAIGAMRef] TrueX completed: \(timeSpent)")
        finishInfillionAd(earnedCredit: didReceiveInfillionCredit)
    }

    func onAdError(_ errorMessage: String) {
        print("[SSAIGAMRef] TrueX error: \(errorMessage)")
        finishInfillionAd(earnedCredit: didReceiveInfillionCredit)
    }

    func onNoAdsAvailable() {
        print("[SSAIGAMRef] TrueX no ads available")
        finishInfillionAd(earnedCredit: didReceiveInfillionCredit)
    }

    func onAdFreePod() {
        print("[SSAIGAMRef] TrueX credit earned (ad-free pod)")
        didReceiveInfillionCredit = true
    }

    func onUserCancelStream() {
        print("[SSAIGAMRef] TrueX user cancel stream")
        tearDownInfillionAd()
        playerViewController.dismiss(animated: false) {
            self.navigationController?.popViewController(animated: true)
        }
    }
}
