import Foundation

/// A custom global actor. Its executor is borrowed from Swift's cooperative thread pool,
/// so blocking work on this actor starves that thread away from all other async tasks.
@globalActor
final actor GlobalActor1 {
    static let shared = GlobalActor1()
}

/// Same as GlobalActor1 but a separate serialised executor, so the two actors
/// can make progress in parallel — each blocking one cooperative-pool thread.
@globalActor
final actor GlobalActor2 {
    static let shared = GlobalActor2()
}
