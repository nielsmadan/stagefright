import Darwin
import Foundation
import StagefrightCore
import Testing

@Test func stateDirectoryRejectsInheritedACLGrantsEvenWithOwnerOnlyMode() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    try changeACL(["+a", "everyone allow list,search,directory_inherit"], at: fixture.paths.directory)
    let child = fixture.paths.directory.appendingPathComponent("private-state")
    let paths = StagefrightPaths(directory: child)
    #expect(throws: StagefrightPathError.insecurePath(child.path)) { try paths.prepare() }
    var attributes = stat()
    try #require(lstat(child.path, &attributes) == 0)
    #expect(attributes.st_mode & 0o777 == 0o700)
}

@Test(arguments: [
    "requests.sqlite3",
    "requests.sqlite3-wal",
    "requests.sqlite3-shm",
    "requests.sqlite3.bootstrap.lock",
    "control.sock.lock",
])
func stateFilesRejectInheritedACLGrantsEvenWithOwnerOnlyMode(filename: String) throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    let directory = fixture.paths.directory
    try changeACL(["+a", "everyone allow read,write,file_inherit,only_inherit"], at: directory)
    let path = directory.appendingPathComponent(filename)
    let descriptor = open(path.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    try #require(descriptor >= 0)
    close(descriptor)
    try changeACL(["-N"], at: directory)
    var attributes = stat()
    try #require(lstat(path.path, &attributes) == 0)
    #expect(attributes.st_mode & 0o777 == 0o600)

    if filename == "control.sock.lock" {
        let store = try fixture.store()
        let service = RequestService(store: store, inspectExecutable: rejectingCommands) { _ in sampleDirectoryInspection }
        #expect(throws: StagefrightPathError.insecurePath(path.path)) {
            try UnixSocketServer(socketURL: fixture.paths.socket, handler: service.handle)
        }
    } else {
        let physical = try #require(realpath(path.path, nil))
        defer { free(physical) }
        #expect(throws: StagefrightPathError.insecurePath(String(cString: physical))) {
            try fixture.store()
        }
    }
}

@Test func denyOnlyACLDoesNotMakeAnOwnerOnlyDirectoryShared() throws {
    let fixture = try TestFixture()
    defer { fixture.remove() }
    try changeACL(["+a", "everyone deny writesecurity"], at: fixture.paths.directory)
    try fixture.paths.prepare()
    #expect(try fixture.store().queue().isEmpty)
}

private func changeACL(_ arguments: [String], at url: URL) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/chmod")
    process.arguments = arguments + [url.path]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
}
