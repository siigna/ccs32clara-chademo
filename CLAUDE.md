# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Bare-metal firmware (STM32F407, libopencm3, no RTOS, no heap) for the Dongguan Longood CCS2→CHAdeMO adapter. Derived from ccs32clara. The adapter acts as a **CCS car (PEV)** towards the charger and as a **CHAdeMO charger** towards the car, and has to bridge their opposite precharge/contactor "engagement" rituals. `readme.md` (sections "Operation" and "Voltage estimation") explains the bridging strategy and is required reading before touching the state machines.

Output is `My407ccs2chademo.bin`; the name matters, the adapter's USB bootloader looks for that file.

## Commands

```sh
git submodule update --init      # libopencm3 (empty dir until this is run)
make get-deps                    # builds libopencm3 for stm32/f4, once
make                             # -> My407ccs2chademo (ELF) + My407ccs2chademo.bin
make V=1                         # show compiler invocations
make clean

# Patch a named variant from configs.json into a built binary (no recompile)
node config.js My407ccs2chademo.bin configs.json C09 c09/My407ccs2chademo.bin
```

Nix (no submodule init or host toolchain needed):

```sh
nix build            # result/My407ccs2chademo.bin
nix build .#C09      # any config name from configs.json is a package
nix develop          # shell with arm-none-eabi-gcc, make, python3, node for the make flow above
```

- `flake.nix` takes libopencm3 from a flake input pinned to the submodule's commit; bump both together. It overrides the Makefile's `date`-based `GITHUB_VERSION` with `<commit date>-<short rev>`. New files must be `git add`ed before Nix sees them. The toolchain is pinned to GCC 14 because that reproduces upstream's CI release binaries almost byte-for-byte; GCC 13 and 15 produce different code.
- Without Nix: needs `arm-none-eabi-gcc` (+ newlib) on PATH. Windows notes: `build-windows.txt`.
- There are no tests and no linter. The Makefile `Test` target points at a `test/` directory that does not exist; `exi/test/` is upstream OpenV2G sample code and is not built. Verification is: it compiles (`-Wall -Wextra -pedantic`), then real charging sessions with serial logs.
- No flashing/debug-probe workflow: firmware is installed by USB stick via the bootloader (see readme "Firmware update").
- CI (`.github/workflows/CI-build.yml`) compiles once, then produces every variant (AV1, V2X, V2X-AO, SX, JDEMO, C09) by patching that one binary with `config.js`. Changes to only `*.md`, `*.txt`, `doc/`, `volts/`, `add_d2_relay/` do not trigger CI.

## Architecture

### Execution model

`src/main.cpp` sets up hardware, then sleeps in `__WFI()`. All work happens in two tasks run by `Stm32Scheduler` from the TIM4 ISR:

- `Ms30Task` — the whole CCS stack: QCA7000 SPI poll → `connMgr` → SLAC/SDP (`homeplug.cpp`) → `tcp` → `pevStateMachine`.
- `Ms100Task` — CHAdeMO (`chademoCharger->Run()`), LED state machine, special-mode selection, stop button, power-off logic, periodic `[sysinfo]`/`[ccs]` log lines, watchdog kick.

CAN RX runs in its own higher-priority ISR and only copies raw frames into `_msgXXX_isr` shadows (`ChademoCharger::HandleCanMessageIsr`); `Run()` later diffs them into the working `_msgXXX` copies and logs changes. Keep that split: no logic or printing in the CAN ISR.

Task code must never block; state machines advance by counting ticks (`CHA_CYCLES_PER_SEC`, etc.). `msleep()` is only for the power-off path.

### The two halves and how they talk

- `ccs/` — CCS/DIN 70121 PEV side, inherited from ccs32clara (C-style, free functions, `module_Mainfunction()` naming). State in the global `_ccs_params` (`src/ccs_params.h`); `checkpoint` numbers there drive the LED states in `main.cpp`.
- `chademo/` — `ChademoCharger` class. Most of it, including CAN message structs/flag enums and a lot of inline logic, lives in `chademoCharger.h`; the state machine is in `chademoCharger.cpp`; GPIO (D1, D2, switch K, adapter contactor) in `chademoHardware.cpp`. States come from the `CHARGER_STATE_LIST` X-macro.
- `exi/` — vendored OpenV2G codec. Only `codec/`, `appHandshake/`, `din/` and `projectExiConnector.c` are compiled (see `OBJSL` in the Makefile); iso1/iso2/xmldsig are present but unused. Avoid editing vendored files; the one local change is recorded in `exi/readme.md`.
- `libopeninv/` — vendored subset (digio, printf, scheduler). `libopencm3/` — submodule.

Coupling between the halves is deliberately narrow:

- `chademoInterface_*()` free functions, all declared in `ccs/pevStateMachine.h`. Some are implemented by the CCS side and polled by CHAdeMO (`ccsInStateEnd`, `ccsPresentVoltageMirrorsTarget`, `ccsCurrentDemandPos`, …), others implemented in `chademoCharger.cpp` and polled by the PEV state machine (`preChargeCompleted`, `carContactorsClosed`, `chargingLoopPos`). This is how CCS PreCharge is stalled until the car closes its contactors.
- `_ccs_params` — CHAdeMO writes the car's target voltage/current/SOC into it, CCS writes the charger's present/max values.
- `_global` (`src/main.h`) — `ccsKickoff` (CHAdeMO finished its discovery run, CCS may start; preset true in SX mode), `ccsLifesign`, `ccsEnded`, `powerOffPending`.

Normal sequence: CHAdeMO discovery run (get target voltage + SOC → estimated battery voltage) → CHAdeMO shuts down, sets `ccsKickoff` → CCS runs up to PreCharge → CHAdeMO restarts and joins → D2 set, car closes contactors → adapter contactor closes → CurrentDemand/ChargingLoop. `soft_reset()` (always-on mode) re-initialises all of this by value-assigning `{}`, so new state belongs in those structs/classes as default-initialised members, not in function-local statics.

### Patchable config (firmware ↔ config.js ↔ configs.json)

Every tunable is one `CONFIG_ITEM(var, "kebab-name", type, default)` line in `src/config_list.h`. The file is included several times with different `CONFIG_ITEM` definitions (X-macro): `main.cpp` emits a packed `ConfigBlock` delimited by `<config>`/`</config>` marker strings into the binary and defines `var` as a `volatile` reference to its value; `main.h` declares the externs.

`config.js` (shared by the Node CLI and the `config.html` browser editor on GitHub Pages) scans a `.bin` for those markers and rewrites `config_value` in place. Consequences:

- Prefer a new `CONFIG_ITEM` over `#ifdef` build flavours; variants are binary patches, not separate compiles.
- Adding or renaming an item means also updating `configs.json`: its `settings` map (description shown in the editor) and any named config in `configs` using it. `applyConfig` fails hard if a config names a field missing from the binary, which breaks CI.
- The `ConfigBlock` layout in `main.h` and the parser in `config.js` must stay in sync.
- New variants also need a patch+upload step and summary text in `CI-build.yml`.
- Special modes (`src/special_modes.cpp`, selected by stop-button presses at power-on) work by overwriting these same config variables at runtime.

### Hardware specifics that constrain code

- App is linked at `0x08020000` (bootloader sits below; `linker.ld`, `APP_ADDRESS`); `main()` relocates VTOR itself.
- Pins are declared in `src/digio_prj.h` and accessed as `DigIo::name`. Suffix `_inverted` means active-low: `Clear()` = on. D2 must be driven inactive (`Set()`) at boot.
- QCA7000 SPI is bit-banged (board wiring rules out hardware SPI).
- `DigIo::power_on_out` latches adapter power; `power_off_no_return()` opens the adapter contactor first, then drops power. Any new fatal path should go through it.
- IWDG is 5 s, kicked in `Ms100Task`.
- No car-side voltage sensor and no temperature sensors, hence the estimated-voltage precharge.

### Logging

`println` (libopeninv printf) to USART1 at 115200 baud (set in `hwinit.cpp`; the `-DUSART_BAUDRATE=921600` in the Makefile is unused). This log is the only field-debugging tool, so keep the existing prefixes (`[cha]`, `[ccs]`, `[sysinfo]`) and log state/value transitions. The printf has no double support: floats are passed **by pointer** (`println("%f", &my_float)`). CCS module verbosity is a bitmask (`ccs/myLogging.h`, `DEFAULT_LOGGINGMASK`).

## Conventions

- C++11, `-fno-exceptions -fno-rtti`, `-nostdlib` (no libc beyond what the repo provides; `memset` is hand-rolled in `main.cpp`). No dynamic allocation. The alternative token `not` is used throughout instead of `!`.
- Source files use CRLF line endings; several have a UTF-8 BOM, and `src/digio_prj.h` and `CI-build.yml` contain non-UTF-8 bytes. Preserve existing encoding and line endings when editing.
- `volts/` holds per-car voltage/SOC logs used to tune the voltage estimator. Most of `doc/` (user manual, bug analysis, charger test results) is inherited from upstream ccs32clara and describes the Foccci board, not this adapter.
- Charging-behaviour changes cannot be validated without real hardware, a car and a charger. Mistakes can weld the contactor or put the car into turtle mode with DTCs (see readme "Problems"). State clearly what was not tested.
