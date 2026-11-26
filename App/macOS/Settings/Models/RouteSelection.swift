import Foundation

enum RouteSelection: Hashable {
    case direct
    case jump(UUID)
    case meshPeer(String)
}
