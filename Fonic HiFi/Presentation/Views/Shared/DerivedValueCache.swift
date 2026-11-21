import Foundation

/// Memoizes one value a view derives in `body`, such as a filtered or
/// sorted library-sized list, and recomputes it only when its key changes.
///
/// Hold it in a private `@State` so it lives as long as the view's identity.
/// It is a cache rather than state: refreshing it during a view update does
/// not invalidate the view, and the first pass computes the value in place,
/// so nothing flashes empty.
@MainActor
final class DerivedValueCache<Key: Equatable, Value> {
    private var entry: (key: Key, value: Value)?

    func value(for key: Key, compute: () -> Value) -> Value {
        if let entry, entry.key == key {
            return entry.value
        }
        let value = compute()
        entry = (key, value)
        return value
    }
}

/// A value a track list is sorted by. A memoized order keys on these, so an
/// edit that would reorder the list is noticed although the tracks are the
/// same objects.
enum TrackSortValue: Equatable {
    case text(String)
    case date(Date)
    case number(Double)
}
