import { describe, expect, test } from "bun:test";
import {
  buildAttemptCommand,
  findMatchingPoolDevice,
  leakedE2EEnvNames,
  parseDevicesJson,
  preferredAcquireSlots,
  resultBundlePathForAttempt,
  selectIosRuntime,
  shouldSkipPoolSlot,
  simctlDeviceEnv,
} from "./sim-pool-simctl";

describe("sim-pool-simctl", () => {
  test("simctlDeviceEnv drops only SIMCTL_CHILD_ variables", () => {
    expect(
      simctlDeviceEnv({
        PATH: "/usr/bin",
        SIMCTL_CHILD_PI_E2E_INVITE_URL: "x",
        SIMCTL_CHILD_E2E_PORT: "1",
        OPPI_E2E_UI_HARNESS: "1",
      }),
    ).toEqual({ PATH: "/usr/bin", OPPI_E2E_UI_HARNESS: "1" });
  });

  test("leakedE2EEnvNames reports E2E variable names and never their values", () => {
    const output = [
      "PATH=/usr/bin",
      "SIMULATOR_DEVICE_NAME=Oppi-Pool-0",
      "PI_E2E_INVITE_URL=oppi://connect?v=3&invite=secret",
      "OPPI_E2E_DEVICE_TOKEN=tok",
      "E2E_PORT=17760",
      "SECOND_E2E_INVITE=x",
      "PI_E2E_INVITE_URL=dup",
      "NOT_E2E_PI_E2E_=1",
      "no-equals-line",
    ].join("\n");
    const names = leakedE2EEnvNames(output);
    expect(names).toEqual(["E2E_PORT", "OPPI_E2E_DEVICE_TOKEN", "PI_E2E_INVITE_URL", "SECOND_E2E_INVITE"]);
    expect(names.join(" ")).not.toContain("secret");
    expect(leakedE2EEnvNames("PATH=/usr/bin\nSIMULATOR_DEVICE_NAME=x\n")).toEqual([]);
  });

  test("retry result bundle paths stay unique", () => {
    expect(resultBundlePathForAttempt("/tmp/OppiTests.xcresult", 0)).toBe("/tmp/OppiTests.xcresult");
    expect(resultBundlePathForAttempt("/tmp/OppiTests.xcresult", 1)).toBe(
      "/tmp/OppiTests-retry1.xcresult",
    );
    expect(resultBundlePathForAttempt("/tmp/result", 2)).toBe("/tmp/result-retry2");
  });

  test("buildAttemptCommand rewrites both flag forms", () => {
    const spaced = buildAttemptCommand(1, [
      "xcodebuild",
      "test",
      "-resultBundlePath",
      "/tmp/OppiTests.xcresult",
      "-scheme",
      "OppiUnitTests",
    ]);
    expect(spaced[2]).toBe("-resultBundlePath");
    expect(spaced[3]).toBe("/tmp/OppiTests-retry1.xcresult");
    const inline = buildAttemptCommand(2, ["xcodebuild", "test", "-resultBundlePath=/tmp/OppiTests.xcresult"]);
    expect(inline[2]).toBe("-resultBundlePath=/tmp/OppiTests-retry2.xcresult");
  });

  test("the device list carries CoreSimulator's last use and data size for retirement", () => {
    const devices = parseDevicesJson(`{
      "devices": {
        "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
          {
            "udid": "U1",
            "name": "Oppi-Pool-1",
            "state": "Shutdown",
            "isAvailable": true,
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro",
            "lastUsedAt": "2026-11-27T17:27:39Z",
            "dataPathSize": 51023462400
          },
          {
            "udid": "U2",
            "name": "Oppi-Pool-2",
            "state": "Shutdown",
            "isAvailable": true,
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro",
            "dataPathSize": -1
          }
        ]
      }
    }`);
    expect(devices[0]).toMatchObject({ lastUsedAt: "2026-11-27T17:27:39Z", dataPathSize: 51023462400 });
    // A device that never booted has no lastUsedAt, and a bad size is no size.
    expect(devices[1].lastUsedAt).toBeUndefined();
    expect(devices[1].dataPathSize).toBe(0);
  });

  test("matching pool device requires runtime and type", () => {
    const devices = parseDevicesJson(`{
      "devices": {
        "com.apple.CoreSimulator.SimRuntime.iOS-18-5": [
          {
            "udid": "U1",
            "name": "Oppi-Pool-0",
            "state": "Booted",
            "isAvailable": true,
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro"
          }
        ],
        "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
          {
            "udid": "U2",
            "name": "Oppi-Pool-0",
            "state": "Shutdown",
            "isAvailable": true,
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro"
          }
        ]
      }
    }`);
    const match = findMatchingPoolDevice(
      devices,
      0,
      "com.apple.CoreSimulator.SimRuntime.iOS-18-5",
      "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro",
    );
    expect(match.match?.udid).toBe("U1");
    const mismatch = findMatchingPoolDevice(
      devices,
      0,
      "com.apple.CoreSimulator.SimRuntime.iOS-26-0",
      "com.apple.CoreSimulator.SimDeviceType.iPad-mini-A17-Pro",
    );
    expect(mismatch.match).toBeUndefined();
    expect(mismatch.mismatches.map((device) => device.udid).sort()).toEqual(["U1", "U2"]);
    expect(shouldSkipPoolSlot(match)).toBe(false);
    expect(shouldSkipPoolSlot(mismatch)).toBe(true);
  });

  test("acquire prefers a matching slot before a runtime mismatch", () => {
    const devices = parseDevicesJson(`{
      "devices": {
        "com.apple.CoreSimulator.SimRuntime.iOS-26-5": [
          {
            "udid": "U0",
            "name": "Oppi-Pool-0",
            "state": "Booted",
            "isAvailable": true,
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro"
          }
        ],
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [
          {
            "udid": "U1",
            "name": "Oppi-Pool-1",
            "state": "Booted",
            "isAvailable": true,
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro"
          }
        ]
      }
    }`);
    expect(
      preferredAcquireSlots(
        [0, 1],
        devices,
        "com.apple.CoreSimulator.SimRuntime.iOS-27-0",
        "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro",
      ),
    ).toEqual([1, 0]);
  });

  test("acquire order is booted matching device, then shut-down matching device, then the rest", () => {
    const runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-0";
    const deviceType = "com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro";
    const device = (slot: number, state = "Shutdown") => ({
      udid: `U${slot}`,
      name: `Oppi-Pool-${slot}`,
      state,
      isAvailable: true,
      deviceTypeIdentifier: deviceType,
      runtime,
    });
    const devices = [device(1), device(2), device(4, "Booted"), device(5, "Booting")];
    const slots = [0, 1, 2, 3, 4, 5];
    expect(preferredAcquireSlots(slots, devices, runtime, deviceType)).toEqual([4, 5, 1, 2, 0, 3]);
  });

  test("latest-stable skips beta runtimes", () => {
    const runtimes = [
      {
        identifier: "com.apple.CoreSimulator.SimRuntime.iOS-18-5",
        platform: "iOS",
        isAvailable: true,
        version: "18.5",
        buildversion: "22F77",
        name: "iOS 18.5",
        bundlePath: "/r/18",
        runtimeRoot: "/r/18",
      },
      {
        identifier: "com.apple.CoreSimulator.SimRuntime.iOS-26-0",
        platform: "iOS",
        isAvailable: true,
        version: "26.0",
        buildversion: "23A5276e",
        name: "iOS 26.0",
        bundlePath: "/r/26",
        runtimeRoot: "/r/26",
      },
    ];
    const stable = selectIosRuntime(runtimes, "latest-stable");
    expect(stable).toBe("com.apple.CoreSimulator.SimRuntime.iOS-18-5");
    const latest = selectIosRuntime(runtimes, "latest");
    expect(latest).toBe("com.apple.CoreSimulator.SimRuntime.iOS-26-0");
  });
});
