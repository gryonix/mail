import Contacts
import ImageIO
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The photos of the address book, small, one after another as the rows come up.
@MainActor @Observable
final class PersonPhotos {
    static let shared = PersonPhotos()
    @ObservationIgnored private let cache = NSCache<NSString, NoteImage>()
    @ObservationIgnored private var asked = Set<String>()
    @ObservationIgnored private let ticks = AnswerTicks()

    func photo(_ id: String) -> NoteImage? {
        ticks.watch(id)
        if let known = cache.object(forKey: id as NSString) { return known }
        if asked.insert(id).inserted {
            Task {
                let data = await Task.detached(priority: .userInitiated) {
                    // Only with a leave given already: looking alone makes the system ask.
                    MailPeople.owns(id) ? MailPeople.shared.card(id)?.imageData.flatMap { PersonPhotos.small($0) } : !PeopleStore.readsSystem ? nil : try? CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: [CNContactThumbnailImageDataKey as CNKeyDescriptor]).thumbnailImageData
                }.value
                guard let data, let image = NoteImage(data: data) else { return }
                cache.setObject(image, forKey: id as NSString)
                ticks.changed(id)
            }
        }
        return nil
    }

    /// The system makes the small picture of its own cards itself.
    nonisolated static func small(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                                                         kCGImageSourceThumbnailMaxPixelSize: 320] as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let to = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(to, image, nil)
        return CGImageDestinationFinalize(to) ? out as Data : nil
    }

    func forget() { cache.removeAllObjects(); asked = []; ticks.allChanged() }
}

extension Image {
    init(_ image: NoteImage) {
        #if os(iOS)
        self.init(uiImage: image)
        #else
        self.init(nsImage: image)
        #endif
    }
}

/// A round picture of a person: the photo, or the first letters on the pale blue of Apple's Contacts.
struct PersonAvatar: View {
    let person: PersonItem
    let size: CGFloat
    @AppStorage(PeopleSettings.photosKey) private var photosOn = true

    var body: some View {
        if photosOn, person.hasPhoto, let photo = PersonPhotos.shared.photo(person.id) {
            Image(photo).resizable().scaledToFill().frame(width: size, height: size).clipShape(.circle)
        } else { Monogram(letters: person.initials, company: person.isCompany, size: size) }
    }
}

struct Monogram: View {
    let letters: String
    var company = false
    let size: CGFloat
    static let colors = [Color(red: 0.67, green: 0.76, blue: 0.89), Color(red: 0.44, green: 0.48, blue: 0.71)]

    var body: some View {
        ZStack {
            LinearGradient(colors: Self.colors, startPoint: .top, endPoint: .bottom)
            if company && letters.count < 2 {
                Image(systemName: "building.2.fill").font(.system(size: size * 0.4)).foregroundStyle(.white)
            } else if letters.isEmpty {
                Image(systemName: "person.fill").font(.system(size: size * 0.62)).foregroundStyle(.white).offset(y: size * 0.04)
            } else {
                Text(letters).font(.system(size: size * 0.43, weight: .bold, design: .rounded)).foregroundStyle(.white).minimumScaleFactor(0.5).lineLimit(1)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        .accessibilityHidden(true)
    }
}
