import Testing
@testable import Ourin

struct PluginPropertyBridgeTests {
    @Test
    func uuidFallbackIsCaseSensitiveAndRoutesExtOnce() {
        let uuid = "R5dVNluBvKjtQqjP0dAuoA=="
        let first = PropertyPlugin(name: "A", path: "/a", id: "a", uuid: uuid, uuidBase: "Suffix")
        let second = PropertyPlugin(name: "B", path: "/b", id: "b", uuid: uuid)
        var writes: [String] = []
        let provider = PluginPropertyProvider(
            plugins: [first, second],
            extGet: { target, _ in target.id },
            extSet: { target, _, _ in writes.append(target.id); return true }
        )
        #expect(provider.get(key: "index(0).uuid") == uuid)
        #expect(provider.get(key: "(a).uuid_base") == "Suffix")
        #expect(provider.get(key: "index(1).uuid_base") == nil)
        #expect(provider.get(key: "(\(uuid)).index") == "0")
        #expect(provider.get(key: "(\(uuid)).ext.value") == "a")
        #expect(provider.set(key: "(\(uuid)).ext.value", value: "ok"))
        #expect(provider.get(key: "(\(uuid.lowercased())).id") == nil)
        #expect(!provider.set(key: "(\(uuid.lowercased())).ext.value", value: "no"))
        #expect(!provider.set(key: "(\(uuid)).uuid_base", value: "no"))
        #expect(writes == ["a"])
        for direct in [PropertyPlugin(name: uuid, path: "/d", id: "d"),
                       PropertyPlugin(name: "D", path: uuid, id: "d"),
                       PropertyPlugin(name: "D", path: "/d", id: uuid)] {
            let priority = PluginPropertyProvider(plugins: [first, direct])
            #expect(priority.get(key: "(\(uuid)).index") == "1")
        }
    }

    @Test
    func extGetDelegatesToPluginBridge() {
        let plugin = PropertyPlugin(name: "Bridge", path: "/plugin/bridge.plugin", id: "bridge-id")
        let provider = PluginPropertyProvider(
            plugins: [plugin],
            extGet: { target, key in
                target.id == "bridge-id" && key == "somekey" ? "plugin-value" : nil
            }
        )

        #expect(provider.get(key: "index(0).ext.somekey") == "plugin-value")
        #expect(provider.get(key: "(bridge-id).ext.missing") == nil)
    }

    @Test
    func extSetDelegatesToPluginBridge() {
        let plugin = PropertyPlugin(name: "Bridge", path: "/plugin/bridge.plugin", id: "bridge-id")
        var calls: [(String, String)] = []
        let provider = PluginPropertyProvider(
            plugins: [plugin],
            extSet: { _, key, value in
                calls.append((key, value))
                return key == "somekey" && value == "x"
            }
        )

        #expect(provider.set(key: "index(0).ext.somekey", value: "x"))
        #expect(calls.count == 1)
        #expect(calls.first?.0 == "somekey")
        #expect(calls.first?.1 == "x")
        #expect(provider.set(key: "index(0).name", value: "no") == false)
    }
}
