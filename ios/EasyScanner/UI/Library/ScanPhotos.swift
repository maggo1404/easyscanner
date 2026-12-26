import SwiftUI
import UIKit

/// Which photo the full-screen viewer opens with.
struct ScanPhotoIndex: Identifiable {
    let id: Int
}

/// A session's photos as a grid of squares.
struct ScanPhotoGrid: View {
    let photos: [URL]
    let turns: SessionPhotos.Orientation?
    let open: (Int) -> Void

    private static let columns = [GridItem(.adaptive(minimum: 104), spacing: Theme.Spacing.xs)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: Self.columns, spacing: Theme.Spacing.xs) {
                ForEach(Array(photos.enumerated()), id: \.element) { i, photo in
                    Button {
                        open(i)
                    } label: {
                        ScanPhotoCell(photo: photo, degrees: turns?.degrees(photo))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Scan photo \(i + 1) of \(photos.count), \(photo.lastPathComponent)"))
                }
            }
            .padding(.horizontal, Theme.Spacing.xs)
        }
    }
}

private struct ScanPhotoCell: View {
    let photo: URL
    /// nil while the session's poses are still being read.
    let degrees: Int?
    @State var picture: UIImage?

    var body: some View {
        Color(uiColor: .secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let picture {
                    Image(uiImage: picture)
                        .resizable()
                        .scaledToFill()
                } else {
                    ProgressView()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.s, style: .continuous))
            .contentShape(Rectangle())
            .task(id: degrees) {
                guard let degrees else { return }
                let file = photo
                picture = await Task.detached(priority: .userInitiated) {
                    SessionPhotos.image(file, maxPx: 320, degrees: degrees)
                }.value
            }
    }
}

/// The photos full screen on black, upright: swipe to page, pinch or double
/// tap to zoom.
struct ScanPhotoViewer: View {
    let photos: [URL]
    let turns: SessionPhotos.Orientation?
    @State private var index: Int
    @Environment(\.dismiss) private var dismiss

    init(photos: [URL], turns: SessionPhotos.Orientation?, index: Int) {
        self.photos = photos
        self.turns = turns
        _index = State(initialValue: index)
    }

    var body: some View {
        NavigationStack {
            TabView(selection: $index) {
                ForEach(Array(photos.enumerated()), id: \.element) { i, photo in
                    ScanPhotoPage(photo: photo, degrees: turns?.degrees(photo) ?? 0, near: abs(i - index) <= 1)
                        .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Color.black)
            .ignoresSafeArea()
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(Text("Scan photo \(index + 1) of \(photos.count), \(name)"))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: index = min(index + 1, photos.count - 1)
                case .decrement: index = max(index - 1, 0)
                @unknown default: break
                }
            }
            .navigationTitle(Text(verbatim: SessionPhotos.counter(index: index, total: photos.count)))
            .navigationSubtitle(Text(verbatim: name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) { dismiss() }
                }
                if photos.indices.contains(index) {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: photos[index])
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var name: String {
        photos.indices.contains(index) ? photos[index].lastPathComponent : ""
    }
}

/// One page; only the shown photo and its neighbours hold a decoded picture.
private struct ScanPhotoPage: View {
    let photo: URL
    let degrees: Int
    let near: Bool
    @State var picture: UIImage?

    var body: some View {
        ZStack {
            if let picture {
                ZoomableImage(image: picture)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: near) {
            guard near else {
                picture = nil
                return
            }
            let file = photo, turn = degrees
            picture = await Task.detached(priority: .userInitiated) {
                SessionPhotos.image(file, maxPx: 3000, degrees: turn)
            }.value
        }
    }
}

private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomingImageView {
        ZoomingImageView(frame: .zero)
    }

    func updateUIView(_ view: ZoomingImageView, context: Context) {
        view.show(image)
    }
}

/// A scroll view that zooms one aspect-fit picture and keeps it centred.
private final class ZoomingImageView: UIScrollView, UIScrollViewDelegate {
    private let picture = UIImageView()
    private var laidOut = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 6
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        picture.contentMode = .scaleAspectFit
        addSubview(picture)
        let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func show(_ image: UIImage) {
        guard picture.image !== image else { return }
        picture.image = image
        laidOut = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // a new picture or a turned screen starts at the whole picture
        if bounds.size != laidOut {
            laidOut = bounds.size
            zoomScale = 1
            picture.frame = CGRect(origin: .zero, size: bounds.size)
            contentSize = bounds.size
        }
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    @objc private func doubleTapped(_ tap: UITapGestureRecognizer) {
        let animated = !UIAccessibility.isReduceMotionEnabled
        if zoomScale > 1 {
            setZoomScale(1, animated: animated)
        } else {
            let p = tap.location(in: picture)
            let w = bounds.width / 3, h = bounds.height / 3
            zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: animated)
        }
    }
}
