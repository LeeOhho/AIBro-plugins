import Foundation
import Testing
@testable import MacMonitorCore

@Test("构建缓存只处理确认时的可再生成目标，新文件、历史会话和符号链接保持原样")
func buildCacheConfirmationIsScopedAndFresh() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory:true)
    defer { try? fm.removeItem(at:home) }
    let now = Date.now, past = now.addingTimeInterval(-20 * 86400)
    @discardableResult func file(_ path:String, date:Date) throws -> URL {
        let target = home.appendingPathComponent(path)
        try fm.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
        try Data(repeating:45,count:8192).write(to:target)
        try fm.setAttributes([.modificationDate:date],ofItemAtPath:target.path)
        return target
    }
    let root = "Library/Developer/Xcode/DerivedData/ModuleCache.noindex/"
    let existing = try file(root + "tool/first.pcm",date:past)
    let recent = try file(root + "tool/in-use.pcm",date:now)
    let personal = try file(root + "tool/photo.png",date:past)
    let session = try file(".codex/sessions/test.jsonl",date:past)
    let tree = try file("Library/Developer/Xcode/DerivedData/App/SourcePackages/checkouts/README.md",date:past)
    let link = home.appendingPathComponent(root + "external.pcm")
    try fm.createSymbolicLink(at:link,withDestinationURL:session)
    let cache = BuildCacheCatalog.xcode
    func inspect() -> BuildCacheCatalog.Plan { cache.plan(home:home,now:now,cancelled:{false}) }
    let first = inspect()
    #expect(first.targets.count == 1)
    #expect(first.totalBytes > 0)
    #expect(BuildCacheCatalog.accepts(cache.item(for:first)))
    for busy in [nil,Set(["com.apple.dt.XCode"])] {
        #expect(!cache.clean(first,home:home,now:now,running:busy,cancelled:{false}).succeeded)
        #expect(fm.fileExists(atPath:existing.path))
    }
    let extra = try file(root + "tool/second.swiftmodule",date:past)
    #expect(!cache.clean(first,home:home,now:now,running:[],cancelled:{false}).succeeded)
    #expect(fm.fileExists(atPath:existing.path))
    let outcome = cache.clean(inspect(),home:home,now:now,running:[],cancelled:{false})
    #expect(outcome.succeeded && outcome.removedItems == 2)
    #expect(!fm.fileExists(atPath:existing.path) && !fm.fileExists(atPath:extra.path))
    for url in [recent,personal,session,tree,link] { #expect(fm.fileExists(atPath:url.path)) }
    #expect(inspect().targets.isEmpty)
}

@Test("缓存根目录的上级为符号链接时不进入，不触及自定义位置")
func buildCacheNeverFollowsAncestorRedirects() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
    defer { try? fm.removeItem(at:home) }
    let caches = home.appendingPathComponent("Library/Caches")
    let other = home.appendingPathComponent("Private")
    let target = other.appendingPathComponent("Code Cache/js/0123456789abcdef_0")
    try fm.createDirectory(at:caches,withIntermediateDirectories:true)
    try fm.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
    try Data(repeating:7,count:1024).write(to:target)
    try fm.setAttributes([.modificationDate:Date.distantPast],ofItemAtPath:target.path)
    try fm.createSymbolicLink(at:caches.appendingPathComponent("Codex"),withDestinationURL:other)
    #expect(BuildCacheCatalog.codex.plan(home:home,now:.now,cancelled:{false}).targets.isEmpty)
    #expect(fm.fileExists(atPath:target.path))
}
