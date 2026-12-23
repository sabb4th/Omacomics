import Testing
// Niente `@testable import OpenComics`: i test compilano i sorgenti direttamente
// nello stesso modulo (vedi template `OpenComicsUnitTest` in project.yml).

@Suite("Permesso Rete locale")
struct LocalNetworkPermissionTests {
    @Test("Il preflight parte da stato sconosciuto")
    @MainActor
    func startsUnknown() {
        let permission = LocalNetworkPermission()
        #expect(permission.status == .unknown)
        permission.stop()
    }
}
