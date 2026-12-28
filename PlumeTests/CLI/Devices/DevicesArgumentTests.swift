import Foundation
import Testing
@testable import Plume

struct DevicesArgumentTests {
    @Test func parsesClaim() throws {
        #expect(try Devices.parse(["claim"]) == .claim(serial: nil, kind: .emulator, form: nil, owner: nil, ttl: 3600, json: false))
        #expect(try Devices.parse(["claim", "R5", "--kind=any", "--form", "tablet", "--owner=ci", "--ttl=60", "--json"])
            == .claim(serial: "R5", kind: .any, form: .tablet, owner: "ci", ttl: 60, json: true))
    }

    @Test func rejectsBadClaims() {
        for arguments in [
            ["claim", "--kind=tv"], ["claim", "--form=watch"], ["claim", "--ttl=0"],
            ["claim", "--ttl=1h"], ["claim", "--owner="], ["claim", "--owner"], ["claim", "a", "b"], ["claim", "--bogus"],
        ] {
            #expect(throws: Devices.UsageError.self, "\(arguments)") { try Devices.parse(arguments) }
        }
    }

    @Test func parsesTheRest() throws {
        #expect(try Devices.parse(["release", "R5", "--force"]) == .release(serial: "R5", mine: false, owner: nil, force: true))
        #expect(try Devices.parse(["release", "--mine", "--owner", "x"]) == .release(serial: nil, mine: true, owner: "x", force: false))
        #expect(try Devices.parse(["renew", "R5", "--ttl=30"]) == .renew(serial: "R5", owner: nil, ttl: 30))
        #expect(try Devices.parse(["installed", "R5", "main"]) == .installed(serial: "R5", branch: "main"))
        #expect(try Devices.parse(["ls", "--json"]) == .list(json: true))
        #expect(try Devices.parse(["list"]) == .list(json: false))
        #expect(try Devices.parse(["prune"]) == .prune)
        #expect(try Devices.parse([]) == .help)
        #expect(try Devices.parse(["--help"]) == .help)
    }

    @Test func rejectsBadReleasesAndOthers() {
        for arguments in [["release"], ["release", "R5", "--mine"], ["renew"], ["installed"], ["installed", "a", "b", "c"],
                          ["ls", "x"], ["prune", "x"], ["frobnicate"]] {
            #expect(throws: Devices.UsageError.self, "\(arguments)") { try Devices.parse(arguments) }
        }
    }

    // MARK: Simulators

    static let udid = "A1B2C3D4-0000-0000-0000-000000000001"

    @Test func parsesSimulatorClaims() throws {
        #expect(try Devices.parse(["claim", "--kind=simulator"])
            == .simulator(.claim(udid: nil, form: nil, runtime: nil, owner: nil, ttl: 3600, json: false)))
        #expect(try Devices.parse(["claim", "--kind", "simulator", Self.udid.lowercased(), "--form=watch", "--runtime", "18.2", "--owner=ci", "--ttl=60", "--json"])
            == .simulator(.claim(udid: Self.udid, form: .watch, runtime: "18.2", owner: "ci", ttl: 60, json: true)))
        #expect(try Devices.parse(["claim", "--form=tablet", "--kind=simulator"])
            == .simulator(.claim(udid: nil, form: .tablet, runtime: nil, owner: nil, ttl: 3600, json: false)))
    }

    @Test func rejectsBadSimulatorClaims() {
        for arguments in [
            ["claim", "--kind=simulator", "emulator-5554"], ["claim", "--kind=simulator", "--form=foldable"],
            ["claim", "--kind=simulator", "--model=x"], ["claim", "--kind=simulator", "--worktree=/x"],
            ["claim", "--kind=simulator", "--runtime="], ["claim", "--runtime=18"], ["claim", "--form=watch"],
        ] {
            #expect(throws: Devices.UsageError.self, "\(arguments)") { try Devices.parse(arguments) }
        }
    }

    @Test func routesAUDIDToTheSimulatorPool() throws {
        #expect(try Devices.parse(["release", Self.udid, "--force"]) == .simulator(.release(udid: Self.udid, owner: nil, force: true)))
        #expect(try Devices.parse(["renew", Self.udid.lowercased(), "--ttl=30"]) == .simulator(.renew(udid: Self.udid, owner: nil, ttl: 30)))
        #expect(try Devices.parse(["installed", Self.udid, "main"]) == .simulator(.installed(udid: Self.udid, branch: "main")))
        #expect(try Devices.parse(["list", "--kind=simulator", "--json"]) == .simulator(.list(json: true)))
        #expect(try Devices.parse(["release", "--mine"]) == .release(serial: nil, mine: true, owner: nil, force: false))
        #expect(throws: Devices.UsageError.self) { try Devices.parse(["list", "--kind=emulator"]) }
    }

    @Test func simulatorClaimPrintsOnlyTheUDID() throws {
        let run = try Run()
        let udid = run.simulators.add(1)
        let (code, console) = run(["claim", "--kind=simulator"])
        #expect(code == 0)
        #expect(console.stdout == "\(udid)\n")
        #expect(console.stderr.contains("==> claimed \(udid) (iPhone 16, iOS 18.2)"))
        #expect(try run.store.loadSimulators().leases[udid]?.owner == .label("/repo/wt"))
    }

    @Test func aTabsSimulatorClaimOpensADeviceTabOnlyForARuntimeItCanDrive() throws {
        let run = try Run()
        let caller = UUID()
        let inTab = ["PLUME_TAB_ID": caller.uuidString, "PLUME_SOCKET": "/app/cli.sock"]
        let tv = run.simulators.add(1, name: "Apple TV", runtime: "tvOS 18.2", state: "Booted")
        let phone = run.simulators.add(2, state: "Booted")

        let tvClaim = run(["claim", "--kind=simulator", tv], environment: inTab)
        #expect(tvClaim.code == 0)
        #expect(tvClaim.console.stderr.contains("no device tab opened: a device tab can't show tvOS 18.2"))
        #expect(try run.store.loadSimulators().leases[tv] != nil)
        #expect(run.app.sent.isEmpty)

        #expect(run(["claim", "--kind=simulator", phone], environment: inTab).code == 0)
        #expect(run.app.sent.map(\.request) == [.showDevice(.init(tabID: caller, kind: .simulator, displayName: "iPhone 16", udid: phone))])
    }

    @Test func simulatorClaimJSON() throws {
        let run = try Run()
        let udid = run.simulators.add(1)
        let (code, console) = run(["claim", "--kind=simulator", "--json", "--owner=ci"])
        #expect(code == 0)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(console.stdout.utf8)) as? [String: Any])
        #expect(object["udid"] as? String == udid)
        #expect(object["name"] as? String == "iPhone 16")
        #expect(object["runtime"] as? String == "iOS 18.2")
        #expect(object["form"] as? String == "phone")
        #expect(object["reused"] as? Bool == false)
    }

    @Test func simulatorExitCodes() throws {
        let run = try Run()
        let booted = run.simulators.add(1, state: "Booted")
        let shut = run.simulators.add(2)
        #expect(run(["claim", "--kind=simulator", booted, "--owner=a"]).code == 0)
        let conflict = run(["claim", "--kind=simulator", booted, "--owner=b"])
        #expect(conflict.code == 2)
        #expect(conflict.console.stderr.contains("\(booted) is leased by another owner"))
        run.simulators.add(3, state: "Booted")
        let capped = run(["claim", "--kind=simulator", shut, "--owner=b"])
        #expect(capped.code == 3)
        #expect(capped.console.stderr.contains("simulator cap reached (2 booted, cap 2)"))
        #expect(capped.console.stderr.contains("booted by hand"))
        #expect(capped.console.stdout.isEmpty)
    }

    @Test func simulatorReleaseRenewInstalledAndList() throws {
        let run = try Run()
        let udid = run.simulators.add(1)
        #expect(run(["claim", "--kind=simulator"]).code == 0)
        #expect(run(["renew", udid, "--ttl=120"]).console.stdout == "renewed \(udid) for 120s\n")
        #expect(run(["installed", udid]).console.stdout == "recorded feature on \(udid)\n")
        let list = run(["list", "--kind=simulator"])
        #expect(list.code == 0)
        #expect(list.console.stdout.hasPrefix("Simulators: 1 booted, cap 2\n"))
        #expect(list.console.stdout.contains("held by /repo/wt (branch feature), expires in 2m"))
        #expect(list.console.stdout.contains("installed: feature"))
        #expect(run(["release", udid]).console.stdout == "released \(udid)\n")
        #expect(run(["release", udid]).console.stdout == "\(udid) was not leased\n")
        #expect(run(["list", "--kind=simulator"]).console.stdout.contains("free, idle 0s, shuts down in 5m"))
        #expect(run.simulators.state(udid) == "Booted")
    }

    @Test func parsesRotate() throws {
        #expect(try Devices.parse(["rotate", "emulator-5554", "left"]) == .rotate(serial: "emulator-5554", clockwise: false, owner: nil))
        #expect(try Devices.parse(["rotate", Self.udid.lowercased(), "right", "--owner=ci"])
            == .simulator(.rotate(udid: Self.udid, clockwise: true, owner: "ci")))
        for arguments in [
            ["rotate"], ["rotate", Self.udid], ["rotate", Self.udid, "up"], ["rotate", Self.udid, "left", "right"],
            ["rotate", Self.udid, "left", "--force"], ["rotate", "vm:1", "left"],
        ] {
            #expect(throws: Devices.UsageError.self, "\(arguments)") { try Devices.parse(arguments) }
        }
    }

    @Test func rotatingAsksTheAppForADeviceYouHold() throws {
        let run = try Run()
        let socket = ["PLUME_SOCKET": "/app/cli.sock"]
        run.app.reply = { _ in
            var response = CLIResponse.success
            response.orientation = "landscape"
            return response
        }
        // A claim also asks the app for its VMs, to count them.
        func rotations() -> [(request: CLIRequest, socket: String)] {
            run.app.sent.filter { if case .rotateDevice = $0.request { true } else { false } }
        }
        let phone = run.simulators.add(1)
        run.env.connect("emulator-5554", avd: "Pixel_8")

        let unleased = run(["rotate", phone, "left"], environment: socket)
        #expect(unleased.code == 1)
        #expect(unleased.console.stderr.contains("not leased; claim it first"))

        #expect(run(["claim", "--kind=simulator", phone]).code == 0)
        #expect(run(["claim", "emulator-5554"]).code == 0)
        #expect(run(["rotate", phone, "left", "--owner=other"], environment: socket).code == 2)
        #expect(run(["rotate", "emulator-5554", "left", "--owner=other"], environment: socket).code == 2)
        #expect(rotations().isEmpty)

        #expect(run(["rotate", phone, "left"], environment: socket).console.stdout == "landscape\n")
        #expect(run(["rotate", "emulator-5554", "right"], environment: socket).code == 0)
        #expect(rotations().map(\.request) == [
            .rotateDevice(.init(udid: phone, clockwise: false)), .rotateDevice(.init(serial: "emulator-5554", clockwise: true)),
        ])
        #expect(rotations().map(\.socket) == ["/app/cli.sock", "/app/cli.sock"])
    }

    @Test func rotatingRefusesWhatDoesNotTurn() throws {
        let run = try Run()
        let socket = ["PLUME_SOCKET": "/app/cli.sock"]
        let watch = run.simulators.add(1, name: "Apple Watch Series 11 (46mm)", runtime: "watchOS 26.2", state: "Booted")
        run.env.connect("R5")
        #expect(run(["claim", "--kind=simulator", watch]).code == 0)
        #expect(run(["claim", "R5"]).code == 0)
        #expect(run(["rotate", watch, "left"], environment: socket).console.stderr.contains("doesn't rotate"))
        #expect(run(["rotate", "R5", "left"], environment: socket).console.stderr.contains("R5 is a physical device, which turns by its own sensor"))
        #expect(run.app.sent.isEmpty)
    }

    @Test func rotatingWithoutASocketAsksForARunningPlume() throws {
        let run = try Run()
        let phone = run.simulators.add(1)
        #expect(run(["claim", "--kind=simulator", phone, "--owner=ci"]).code == 0)
        let refused = run(["rotate", phone, "left", "--owner=ci"], environment: ["PLUME_TAB_ID": UUID().uuidString])
        #expect(refused.code == 1)
        #expect(refused.console.stderr.contains("rotating needs a running Plume"))
    }

    @Test func rotatingExplainsAnOlderPlume() throws {
        let run = try Run()
        let phone = run.simulators.add(1)
        #expect(run(["claim", "--kind=simulator", phone]).code == 0)
        run.app.reply = { _ in .failure("bad request: unknown command devices.rotate") }
        let refused = run(["rotate", phone, "left"], environment: ["PLUME_SOCKET": "/app/cli.sock"])
        #expect(refused.code == 1)
        #expect(refused.console.stderr.contains("the running Plume can't rotate a device; update it"))
    }

    @Test func parsesFoldAndUnfold() throws {
        #expect(try Devices.parse(["fold", Self.udid.lowercased()]) == .simulator(.fold(udid: Self.udid, folded: true, owner: nil)))
        #expect(try Devices.parse(["unfold", Self.udid, "--owner=ci"]) == .simulator(.fold(udid: Self.udid, folded: false, owner: "ci")))
        for arguments in [
            ["fold"], ["unfold", Self.udid, Self.udid], ["fold", Self.udid, "--force"], ["fold", "vm:1"], ["fold", "emulator-5554"],
        ] {
            #expect(throws: Devices.UsageError.self, "\(arguments)") { try Devices.parse(arguments) }
        }
    }

    @Test func foldingAsksTheAppForASimulatorYouHold() throws {
        let run = try Run()
        let socket = ["PLUME_SOCKET": "/app/cli.sock"]
        func folds() -> [CLIRequest] {
            run.app.sent.map(\.request).filter { if case .foldDevice = $0 { true } else { false } }
        }
        let duo = run.simulators.add(1, name: "iPhone Duo")

        let unleased = run(["fold", duo], environment: socket)
        #expect(unleased.code == 1)
        #expect(unleased.console.stderr.contains("not leased; claim it first"))
        #expect(run(["claim", "--kind=simulator", duo]).code == 0)
        #expect(run(["fold", duo, "--owner=other"], environment: socket).code == 2)
        #expect(folds().isEmpty)

        #expect(run(["unfold", duo], environment: socket).console.stdout == "unfolded\n")
        #expect(run(["fold", duo], environment: socket).console.stdout == "folded\n")
        #expect(folds() == [.foldDevice(.init(udid: duo, folded: false)), .foldDevice(.init(udid: duo, folded: true))])

        run.app.reply = { _ in .failure("iPhone 17 doesn't fold") }
        let refused = run(["fold", duo], environment: socket)
        #expect(refused.code == 1)
        #expect(refused.console.stdout.isEmpty)
        #expect(refused.console.stderr.contains("iPhone 17 doesn't fold"))
    }

    @Test func foldingNeedsARunningPlumeThatCanFold() throws {
        let run = try Run()
        let duo = run.simulators.add(1, name: "iPhone Duo")
        #expect(run(["claim", "--kind=simulator", duo, "--owner=ci"]).code == 0)
        let alone = run(["fold", duo, "--owner=ci"], environment: ["PLUME_TAB_ID": UUID().uuidString])
        #expect(alone.code == 1)
        #expect(alone.console.stderr.contains("folding needs a running Plume"))

        run.app.reply = { _ in .failure("bad request: unknown command devices.fold") }
        let older = run(["unfold", duo, "--owner=ci"], environment: ["PLUME_SOCKET": "/app/cli.sock"])
        #expect(older.code == 1)
        #expect(older.console.stderr.contains("the running Plume can't fold a device; update it"))
    }

    @Test func listingSimulatorsNeverRunsADB() throws {
        let run = try Run()
        run.env.adbFailure = "adb is gone"
        run.simulators.add(1, state: "Booted")
        let (code, console) = run(["list", "--kind=simulator", "--json"])
        #expect(code == 0)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(console.stdout.utf8)) as? [String: Any])
        let simulators = try #require(object["simulators"] as? [String: Any])
        #expect(simulators["cap"] as? Int == 2)
        #expect(simulators["booted"] as? Int == 1)
    }

    @Test func plainListAddsTheSimulatorSectionWhenXcodeIsThere() throws {
        let run = try Run()
        run.env.connect("R5")
        #expect(!run(["ls"]).console.stdout.contains("Simulators"))
        run.simulators.available = true
        run.simulators.add(1, state: "Booted")
        let list = run(["ls"]).console.stdout
        #expect(list.contains("R5"))
        #expect(list.contains("Simulators: 1 booted, cap 2"))
        #expect(list.contains("booted by hand, claim by UDID"))
    }

    @Test func releaseMineIncludesSimulators() throws {
        let run = try Run()
        run.env.connect("R5")
        let udid = run.simulators.add(1)
        #expect(run(["claim", "R5"]).code == 0)
        #expect(run(["claim", "--kind=simulator"]).code == 0)
        #expect(run(["release", "--mine"]).console.stdout == "released R5, \(udid)\n")
        #expect(try run.store.loadSimulators().leases.isEmpty)
    }

    // MARK: Closing the tab a claim opened

    private static let ownerSocket = "/app/cli.sock"

    private func claimInTab(_ run: Run, _ caller: UUID) -> (udid: String, environment: [String: String]) {
        run.env.connect("emulator-5554", avd: "Pixel_8")
        run.simulators.available = true
        let udid = run.simulators.add(1)
        let environment = ["PLUME_TAB_ID": caller.uuidString, "PLUME_SOCKET": Self.ownerSocket]
        #expect(run(["claim", "emulator-5554"], environment: environment).code == 0)
        #expect(run(["claim", "--kind=simulator", udid], environment: environment).code == 0)
        return (udid, environment)
    }

    private func closeRequests(_ run: Run) -> [CLIRequest] {
        run.app.sent.filter { $0.socket == Self.ownerSocket }.map(\.request).filter {
            if case .closeClaimedDeviceTab = $0 { true } else { false }
        }
    }

    private static func emulatorClose(_ caller: UUID) -> CLIRequest {
        .closeClaimedDeviceTab(.init(tabID: caller, kind: .emulator, serial: "emulator-5554", avdID: "Pixel_8"))
    }

    private static func simulatorClose(_ caller: UUID, udid: String) -> CLIRequest {
        .closeClaimedDeviceTab(.init(tabID: caller, kind: .simulator, udid: udid))
    }

    @Test func releasingOneDeviceClosesTheTabItsClaimOpened() throws {
        let run = try Run()
        let caller = UUID()
        let (udid, environment) = claimInTab(run, caller)
        #expect(closeRequests(run).isEmpty)

        #expect(run(["release", "emulator-5554"], environment: environment).code == 0)
        #expect(closeRequests(run) == [Self.emulatorClose(caller)])

        #expect(run(["release", udid], environment: environment).code == 0)
        #expect(closeRequests(run) == [Self.emulatorClose(caller), Self.simulatorClose(caller, udid: udid)])
    }

    @Test func releaseMineClosesEveryTabItsClaimsOpened() throws {
        let run = try Run()
        let caller = UUID()
        let (udid, environment) = claimInTab(run, caller)
        #expect(run(["release", "--mine"], environment: environment).code == 0)
        #expect(closeRequests(run) == [Self.emulatorClose(caller), Self.simulatorClose(caller, udid: udid)])
    }

    @Test func aForcedReleaseAsksTheOwnersAppNotTheCallers() throws {
        let run = try Run()
        let caller = UUID()
        let (udid, _) = claimInTab(run, caller)
        let other = ["PLUME_TAB_ID": UUID().uuidString, "PLUME_SOCKET": "/other/cli.sock"]
        #expect(run(["release", "emulator-5554", "--force"], environment: other).code == 0)
        #expect(run(["release", udid, "--force"], environment: other).code == 0)
        #expect(closeRequests(run) == [Self.emulatorClose(caller), Self.simulatorClose(caller, udid: udid)])
        #expect(!run.app.sent.contains { $0.socket == "/other/cli.sock" })
    }

    @Test func releasingALabelsLeaseAsksNoApp() throws {
        let run = try Run()
        run.env.connect("R5")
        #expect(run(["claim", "R5", "--owner=ci"]).code == 0)
        #expect(run(["release", "R5", "--owner=ci"]).code == 0)
        #expect(run.app.sent.isEmpty)
    }

    // MARK: Owners

    @Test func ownerFlagWinsThenTheTabThenTheWorktree() throws {
        let env = FakeDeviceEnvironment()
        let tab = UUID()
        let inTab = ["PLUME_TAB_ID": tab.uuidString, "PLUME_SOCKET": "/app/cli.sock"]
        #expect(try Devices.claimant(ownerFlag: "ci", environment: inTab, devices: env).owner == .label("ci"))
        let tabClaimant = try Devices.claimant(ownerFlag: nil, environment: inTab, devices: env)
        #expect(tabClaimant == DeviceClaimant(owner: .tab(id: tab, app: "/app/cli.sock"), worktree: "/repo/wt", branch: "feature"))
        #expect(try Devices.claimant(ownerFlag: nil, environment: ["PLUME_TAB_ID": tab.uuidString], devices: env).owner == .label("/repo/wt"))
        env.owner = nil
        #expect(throws: CLIFailure.self) { try Devices.claimant(ownerFlag: nil, environment: [:], devices: env) }
    }

    // MARK: main

    struct Run {
        let env = FakeDeviceEnvironment()
        let app = FakeDeviceAppClient()
        let simulators = FakeSimulatorEnvironment(available: false)
        let store: DeviceRegistryStore
        init() throws { store = try makeDeviceStore() }

        func callAsFunction(_ arguments: [String], environment: [String: String] = [:]) -> (code: Int32, console: BufferConsole) {
            let console = BufferConsole()
            let code = Devices.main(
                arguments, environment: environment, console: console, devices: env, store: store, app: app,
                simulators: simulators, limits: DeviceLimits()
            )
            return (code, console)
        }
    }

    @Test func claimPrintsOnlyTheSerialOnStdout() throws {
        let run = try Run()
        run.env.connect("emulator-5554", avd: "Pixel_8")
        let (code, console) = run(["claim"])
        #expect(code == 0)
        #expect(console.stdout == "emulator-5554\n")
        #expect(console.stderr == "==> claimed emulator-5554 (Pixel_8)\n")
    }

    @Test func claimingFromATabShowsTheDeviceThereAndRecordsTheTab() throws {
        let run = try Run()
        run.env.connect("emulator-5554", avd: "Pixel_8")
        let caller = UUID()
        let deviceTab = UUID()
        run.app.reply = { _ in CLIResponse(ok: true, tabID: deviceTab, created: true) }
        let (code, console) = run(["claim"], environment: ["PLUME_TAB_ID": caller.uuidString, "PLUME_SOCKET": "/app/cli.sock"])

        #expect(code == 0)
        #expect(console.stdout == "emulator-5554\n")
        #expect(run.app.sent.map(\.socket) == ["/app/cli.sock"])
        #expect(run.app.sent.first?.request == .showDevice(.init(tabID: caller, kind: .emulator, serial: "emulator-5554", avdID: "Pixel_8")))
        let lease = try #require(try run.store.load().devices["emulator-5554"])
        #expect(lease.deviceTabID == deviceTab)
        #expect(lease.deviceTabCreatedByClaim)

        run.app.reply = { _ in CLIResponse(ok: true, tabID: deviceTab, created: false) }
        #expect(run(["claim"], environment: ["PLUME_TAB_ID": caller.uuidString, "PLUME_SOCKET": "/app/cli.sock"]).code == 0)
        #expect(try run.store.load().devices["emulator-5554"]?.deviceTabCreatedByClaim == true)
    }

    @Test func aDeviceTabThatFailsToOpenStillClaims() throws {
        let run = try Run()
        run.env.connect("R5")
        run.app.reply = { _ in throw CLISocket.ClientError.unreachable("gone") }
        let (code, console) = run(["claim", "R5"], environment: ["PLUME_TAB_ID": UUID().uuidString, "PLUME_SOCKET": "/app/cli.sock"])

        #expect(code == 0)
        #expect(console.stdout == "R5\n")
        #expect(console.stderr.contains("couldn't open a device tab: Plume isn't running (gone)"))
        #expect(try run.store.load().devices["R5"]?.deviceTabID == nil)
        #expect(run(["claim", "R5", "--owner=ci"]).code == 2)
        #expect(run.app.sent.count == 1)
    }

    @Test func claimJSON() throws {
        let run = try Run()
        run.env.connect("R5")
        let (code, console) = run(["claim", "R5", "--json", "--owner=ci"])
        #expect(code == 0)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(console.stdout.utf8)) as? [String: Any])
        #expect(object["serial"] as? String == "R5")
        #expect(object["kind"] as? String == "physical")
        #expect(object["reused"] as? Bool == false)
        #expect((object["owner"] as? [String: String]) == ["label": "ci"])
    }

    @Test func exitCodesFollowDevicePool() throws {
        let run = try Run()
        run.env.connect("R5")
        #expect(run(["claim", "R5", "--owner=a"]).code == 0)
        let conflict = run(["claim", "R5", "--owner=b"])
        #expect(conflict.code == 2)
        #expect(conflict.console.stderr.contains("R5 is leased by another owner"))
        #expect(conflict.console.stdout.isEmpty)
        let exhausted = run(["claim", "--kind=physical", "--owner=b"])
        #expect(exhausted.code == 3)
        #expect(exhausted.console.stderr.contains("held by a"))
        let usage = run(["claim", "--kind=tv"])
        #expect(usage.code == 1)
        #expect(usage.console.stderr.contains("usage: plume devices"))
        #expect(run(["renew", "R9", "--owner=a"]).code == 1)
    }

    @Test func releaseRenewInstalledAndList() throws {
        let run = try Run()
        run.env.connect("R5")
        run.env.forms["R5"] = .phone
        #expect(run(["claim", "R5"]).code == 0)
        #expect(run(["renew", "R5", "--ttl=120"]).console.stdout == "renewed R5 for 120s\n")
        #expect(run(["installed", "R5"]).console.stdout == "recorded feature on R5\n")
        let list = run(["ls"]).console.stdout
        #expect(list.contains("R5"))
        #expect(list.contains("held by /repo/wt (branch feature), expires in 2m"))
        #expect(list.contains("installed: feature"))
        #expect(run(["release", "--mine"]).console.stdout == "released R5\n")
        #expect(run(["release", "R5"]).console.stdout == "R5 was not leased\n")
        #expect(run(["ls"]).console.stdout.contains("free"))
    }

    @Test func listJSONHasEveryRow() throws {
        let run = try Run()
        run.env.connect("emulator-5554", avd: "Pixel_8")
        let (code, console) = run(["list", "--json"])
        #expect(code == 0)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(console.stdout.utf8)) as? [String: Any])
        let rows = try #require(object["devices"] as? [[String: Any]])
        #expect(rows.count == 1)
        #expect(rows.first?["avd"] as? String == "Pixel_8")
        #expect(rows.first?["state"] as? String == "device")
    }

    @Test func helpGoesToStdout() throws {
        let run = try Run()
        let (code, console) = run(["help"])
        #expect(code == 0)
        #expect(console.stdout.hasPrefix("usage: plume devices"))
    }
}
