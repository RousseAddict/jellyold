import UIKit

// MARK: - DropdownMenu
//
// A short menu that drops down from the nav bar button at the top left, over the page
// (Home's Downloads and Log Out). Drawn by hand: a UIActionSheet rises from the bottom of
// an iPhone, far from the button that opened it, and is a popover on an iPad.
//
// A dimmed layer over the whole screen, nav bar included, closes the menu on any touch
// outside it — so touching the menu button again closes it too, and nothing under it can
// be tapped by accident. A row runs its action once the menu has faded out, so a pushed
// page or a confirmation never fights the animation. It closes itself on rotation rather
// than chase the bar's new height.

final class DropdownMenu: UIView {

    struct Item {
        let title: String
        let image: UIImage?
        let action: () -> Void

        init(title: String, image: UIImage?, action: @escaping () -> Void) {
            self.title = title
            self.image = image
            self.action = action
        }
    }

    private static let rowHeight: CGFloat = 44
    private static let width: CGFloat = 200
    private static let corner: CGFloat = 8

    private let items: [Item]
    private let panel = UIView()
    private var closing = false

    init(items: [Item]) {
        self.items = items
        super.init(frame: .zero)
        backgroundColor = UIColor(white: 0, alpha: 0.35)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        accessibilityViewIsModal = true

        panel.backgroundColor = UIColor(red: 0.17, green: 0.17, blue: 0.22, alpha: 1)
        panel.layer.cornerRadius = DropdownMenu.corner
        panel.layer.borderWidth = 1 / UIScreen.main.scale
        panel.layer.borderColor = UIColor(white: 1, alpha: 0.12).cgColor
        // With a shadowPath (set in show), so the A5 doesn't work the shadow out per frame.
        panel.layer.shadowColor = UIColor.black.cgColor
        panel.layer.shadowOpacity = 0.5
        panel.layer.shadowRadius = 8
        panel.layer.shadowOffset = CGSize(width: 0, height: 3)
        addSubview(panel)

        let w = DropdownMenu.width
        let h = DropdownMenu.rowHeight
        for (i, item) in items.enumerated() {
            if i > 0 {
                let line = UIView(frame: CGRect(x: 12, y: CGFloat(i) * h, width: w - 24, height: 1 / UIScreen.main.scale))
                line.backgroundColor = UIColor(white: 1, alpha: 0.08)
                panel.addSubview(line)
            }
            let row = DropdownMenuRow(item: item)
            row.tag = i
            row.frame = CGRect(x: 0, y: CGFloat(i) * h, width: w, height: h)
            row.addTarget(self, action: #selector(rowTapped(_:)), for: .touchUpInside)
            panel.addSubview(row)
        }

        NotificationCenter.default.addObserver(self, selector: #selector(orientationChanged),
                                               name: UIApplication.didChangeStatusBarOrientationNotification,
                                               object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // Over the navigation controller's whole view — above MiniPlayerBar, which floats there
    // too — with the menu just under the bar's left end. The bar's frame is read now, not
    // cached: on iOS 7+ it sits under the status bar, on iOS 6 at the top of this view.
    func show(in nav: UINavigationController) {
        guard let host = nav.view else { return }
        frame = host.bounds
        host.addSubview(self)
        let bar = nav.navigationBar
        let barBottom = bar.convert(bar.bounds, to: host).maxY
        panel.frame = CGRect(x: 6, y: barBottom + 6, width: DropdownMenu.width,
                             height: CGFloat(items.count) * DropdownMenu.rowHeight)
        panel.layer.shadowPath = UIBezierPath(roundedRect: panel.bounds,
                                              cornerRadius: DropdownMenu.corner).cgPath
        alpha = 0
        panel.transform = CGAffineTransform(translationX: 0, y: -8)
        UIView.animate(withDuration: 0.18, animations: {
            self.alpha = 1
            self.panel.transform = .identity
        })
    }

    func close(then action: (() -> Void)? = nil) {
        guard !closing else { return }
        closing = true
        UIView.animate(withDuration: 0.15, animations: {
            self.alpha = 0
        }, completion: { _ in
            self.removeFromSuperview()
            action?()
        })
    }

    // The rows are controls and keep their own touches; anything reaching this view landed
    // outside the menu.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        close()
    }

    @objc private func rowTapped(_ sender: UIControl) {
        guard sender.tag >= 0, sender.tag < items.count else { return }
        close(then: items[sender.tag].action)
    }

    @objc private func orientationChanged() {
        close()
    }
}

// One row: the item's white bar icon, then its title. Highlighted while touched, inset from
// the panel's edges so the rounded corners need no clipping.
private final class DropdownMenuRow: UIControl {
    private let highlight = UIView()
    private let icon = UIImageView()
    private let label = UILabel()

    init(item: DropdownMenu.Item) {
        super.init(frame: .zero)
        backgroundColor = .clear

        highlight.backgroundColor = UIColor(white: 1, alpha: 0.1)
        highlight.layer.cornerRadius = 6
        highlight.isHidden = true
        highlight.isUserInteractionEnabled = false
        addSubview(highlight)

        icon.image = item.image
        icon.contentMode = .center
        icon.isUserInteractionEnabled = false
        addSubview(icon)

        label.backgroundColor = .clear   // iOS 6: UILabel defaults to white
        label.textColor = .white
        label.font = UIFont.systemFont(ofSize: 16)
        label.text = item.title
        label.isUserInteractionEnabled = false
        addSubview(label)

        isAccessibilityElement = true
        accessibilityLabel = item.title
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override var isHighlighted: Bool {
        didSet { highlight.isHidden = !isHighlighted }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        highlight.frame = bounds.insetBy(dx: 4, dy: 3)
        icon.frame = CGRect(x: 12, y: 0, width: 24, height: bounds.height)
        label.frame = CGRect(x: 46, y: 0, width: bounds.width - 54, height: bounds.height)
    }
}
