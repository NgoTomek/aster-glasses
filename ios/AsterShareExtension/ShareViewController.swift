// Patch M5 "Aster" share sheet (docs/memory-import-m5/SPEC.md rev 2 §3.1, §8). Owner P1. Extension-only.
//
// While the attachments are copied and sealed the sheet shows a spinner only. "Sent to Aster" (icon + first
// thumbnail) appears ONLY after the job folder was renamed into the inbox; it closes after 0.6 s, or at once on a
// tap. An error line stays until tapped. The extension never says "Saved": the app saves after the drain.

import UIKit

final class ShareViewController: UIViewController {
    private let card = UIView()
    private let icon = UIImageView()
    private let thumb = UIImageView()
    private let label = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var started = false
    private var finished = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.25)

        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 18
        card.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(card)

        icon.image = UIImage(named: "AsterMark")
        icon.contentMode = .scaleAspectFit
        icon.isHidden = true
        thumb.contentMode = .scaleAspectFill
        thumb.clipsToBounds = true
        thumb.layer.cornerRadius = 8
        thumb.isHidden = true
        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        label.numberOfLines = 0
        spinner.startAnimating()

        let stack = UIStackView(arrangedSubviews: [icon, thumb, label, spinner])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.widthAnchor.constraint(equalToConstant: 260),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            icon.widthAnchor.constraint(equalToConstant: 44),
            icon.heightAnchor.constraint(equalToConstant: 44),
            thumb.widthAnchor.constraint(equalToConstant: 96),
            thumb.heightAnchor.constraint(equalToConstant: 96),
        ])
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        var plan: [SharePlanItem] = []
        for item in items {
            for provider in item.attachments ?? [] {
                if let source = SharePlan.classify(provider) { plan.append(SharePlanItem(provider: provider, source: source)) }
            }
        }
        let writer = InboxWriter()
        Task { @MainActor [weak self] in
            let outcome = await writer.send(plan)
            self?.show(outcome)
        }
    }

    private func show(_ outcome: ShareOutcome) {
        spinner.stopAnimating()
        spinner.isHidden = true
        icon.isHidden = false
        switch outcome {
        case .sent(let thumbnail):
            label.text = InboxShareLine.sent
            if let thumbnail, let image = UIImage(data: thumbnail) {
                thumb.image = image
                thumb.isHidden = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.finish(sent: true) }
        case .failed(let error):
            label.text = error.line
            failed = true
        }
    }

    private var failed = false

    @objc private func tapped() {
        guard spinner.isHidden else { return }
        finish(sent: !failed)
    }

    private func finish(sent: Bool) {
        guard !finished else { return }
        if !sent, label.text == nil { return }
        finished = true
        if sent {
            extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
        } else {
            extensionContext?.cancelRequest(withError: NSError(domain: "app.aster.pocket.share", code: 1))
        }
    }
}
