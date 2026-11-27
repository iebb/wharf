import Foundation
import TelegramAPI

extension TelegramService {
    /// The signed-in account's small profile photo, or nil when it has none.
    /// Used for the connection's icon slot (design §10.3). Never the full photo.
    public func accountPhoto() async throws -> Data? {
        try await perform {
            let api = try await self.primary()
            let users = try await api.users.getUsers(id: [.inputUserSelf(TL.InputUserSelf())])
            guard case let .user(user) = users.first, let photo = Self.photo(user.photo) else { return nil }
            let peer = TelegramPeer(kind: .user, id: user.id, accessHash: user.accessHash ?? 0)
            let epoch = self.generation
            let location = Self.chatPhotoLocation(self.input(peer), photo: photo)
            var output = Data()
            while output.count < 1 << 20 {
                let bytes = try await self.fileChunk(location, dc: photo.dc, offset: Int64(output.count))
                try self.check(epoch)
                output.append(bytes)
                if bytes.count < 524_288 { break }
            }
            return output.isEmpty ? nil : output
        }
    }
}
