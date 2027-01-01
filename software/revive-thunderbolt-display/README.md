# The iMac as a Thunderbolt display, without an app on the Mac (experiment, started 2026-12-22)

Goal (Mike): a Mac recognises the iMac as a display over Thunderbolt, also in the startup picker, FileVault and Recovery.
No HDMI, no app. Not proven. Nobody was found who has done it.

## The idea

A Mac sends a Thunderbolt display's picture as packets over the cable. The iMac's Thunderbolt chip forwards packets by a
table (path entries: incoming number, outgoing port). Linux fills that table, and the outgoing port can be the memory
port (NHI): thunderbolt_net already receives that way, and the NHI also has a raw mode. So the picture packets could land
in memory and be shown by revive-kms-present, with no wire from the Thunderbolt chip to the panel.

## What has to be true, in this order

1. The Mac's first question (a config read of the router at the other end) is answered by us. Today the chip answers with an
   error, and both sides then talk as computers (XDomain; see tb_scan_port in Linux's tb.c). `tb-probe` tests two ways:
   - `listen`: does the question also reach the control ring, so that we can answer it?
   - `quiet`: with our driver unloaded, does the Mac take the chip for a device?
2. The Mac accepts our answers as a display: router and ports with a display output, then the display's own data over the
   AUX path (DPCD, EDID, link training).
3. The video path (path number 9 in Linux's tunnel.c) goes to the memory port without losing packets.
4. The packets are turned into a picture in time.

## Going on from another Mac

1. Pull the branch `rename`. Copy the folder `reviveos/keys/` over from the first Mac by hand (AirDrop); it is never in git.
2. Run `software/revive-thunderbolt-display/test-driver/setup.sh` (Docker has to run). It builds the driver and starts nothing on an iMac.
3. Read the last chapters below first: **three of the five full runs crashed the MacBook**, every one that sent "clock recovery done" (0x1D).
   `TRAIN=none` and `TRAIN=link:10` didn't; with `link:10` the picture arrived (run C).

Logs of the two crash runs: `runs/`.

## Rules

- Nothing is written to the Thunderbolt chip's own memory (NVM) without a saved copy and a tested way back.
- Not in any release until it works on a real iMac. The app's picture and HDMI stay as they are.

## Results, 2026-12-22 (iMac3, Late 2015, MacBook Air M2 with macOS 15.8, Thunderbolt 2)

**1. The chip can be handed to the Mac.** With the router's "enumerated" mark cleared and the cable port written as its
upstream port, macOS lists the iMac's chip as a Thunderbolt device (route 1, 12 ports) and starts its own
`AppleThunderboltDPOutAdapterCM` on port 10. What it takes:
- write router words 1 to 3 *after* the link is up; the chip resets itself about 0.4 s later (upstream port back to 5), so
  keep reading and write again at once. After the second time the Mac takes it.
- load the driver with `xdomain=0`, otherwise the Mac takes the iMac for a computer first.
- afterwards the iMac's own driver can't use the chip any more (error -5) until the iMac restarts.
- port 10 has no screen behind it on this iMac, so the Mac sees a display output with nothing plugged in.

**2. For Intel Macs: macOS has the sending side of Target Display Mode built in** (`AppleThunderboltEDMSource`, macOS 15.8).
It starts by itself when the computer at the other end of the cable
announces the service `extdisp`. The iMac keeps its chip and decides where the Mac's packets go, so they can go to memory.
Apple's receiver (`AppleThunderboltEDMSink`, Intel Macs) answers the display conversation (AUX, EDID, hot plug) in software too.

What the receiver does (read from Apple's Intel driver, to talk to it):
- service `extdisp`: protocol 3, version 1, revision 1, settings 0x10050
- messages are XDomain packets with protocol UUID 9a3d9015-3bac-4186-a946-89ee949888ab. After the UUIDs: +0x20 type,
  +0x24 result. Types: 1 log in, 3 activate, 5 log out; the answer is the type + 1. Result 0 = fine, 6 = busy.
- log in request: +0x10 the Mac's UUID, +0x28 and +0x2a (16 bit) path numbers for video and AUX, +0x30 and +0x35 (32 bit)
  more settings, +0x35 probably its DP abilities
- log in answer: +0x28 (16 bit) path number for AUX back to the Mac, +0x2b (32 bit) the receiver's DP abilities
- video goes to hop 9 of the display output port, AUX to hop 8, AUX back to the Mac from hop 8

**Which Macs send:** `AppleThunderboltEDMSource::start` asks the Mac's own Thunderbolt chip for its type (`getChipType`): 1 to 6
go on, 7 only for 13 listed Intel board IDs, everything else stops. The M2 (device 0x2004) is type 13; all Apple chips are 11 to
15. The code is in the M2's kernel but never runs there. Not tried yet with an Intel Mac.

**Apple silicon, what is left for route 1:** the Mac builds the picture tunnel only when port 10 says a screen is plugged in, and
its AUX questions then go out of the chip's display pins, not to memory. Idea to try: on Thunderbolt docks those pins are the
second connector. If that is so here, a Mini DisplayPort to HDMI adapter in the iMac's second Thunderbolt port plus the capture
stick would give a real display (startup screen, lock screen, no app) over one Thunderbolt cable to the Mac.

**After a test with the swapped driver: never a normal restart.** iMac3 crashed on `systemctl reboot` (2026-12-22, log read
from the crash screen's QR code): `device_shutdown` called into the unloaded test driver, which had left a device behind. The
drives were already closed. End such a test with `sync`, `echo u > /proc/sysrq-trigger`, `echo b > /proc/sysrq-trigger`
(restarts without shutting devices down), or switch the iMac off. A released chip also keeps waking a sleeping Mac on the
other end of the cable: unplug it after the test. Nothing in Revive Display itself swaps this driver.

## Another way without an app: macOS Screen Sharing in High Performance mode (looked at 2026-12-22, not tried live)

The Mac makes a virtual display for the viewer and sends it as HEVC 4:4:4 over UDP. Needs Apple silicon, macOS 14 or later,
Screen Sharing switched on, and the Mac's login typed on the iMac. At most 3840 x 2160, 60 Hz. Free receivers exist:
OrchardScreen (MIT, Linux preview) and iShareScreen / pippin (AGPL, don't copy code from them).

- iMac3's processor decodes 2560 x 1440 HEVC 4:4:4 at 40 Mbit/s with 53 pictures a second (one thread) to 97 (4 threads,
  file encoded with wavefronts), 122 with frame threads (more delay). Test file from x265, not a real Mac stream.
- The Mac's own screen goes dark. `ScreensharingAgent` (macOS 15.8) skips that when `BlankScreen` is false in
  `/Library/Preferences/com.apple.RemoteManagement` ("not setting exclusive flag"). Read from the program, not tried.
- **The Mac's own keyboard and trackpad stop working during the session.** `screensharingd` starts an event filter with every
  virtual display of the logged-in user, and its callback always returns 1 (= don't pass the event on). No setting turns it
  off. With only Screen Sharing on, Escape on the Mac's keyboard ends the session.

So the iMac can take over a Mac this way (keyboard and mouse on the iMac), but it can't be an extra display next to a MacBook
in use. No picture before macOS has started.

The keyboard filter belongs to the display session: it starts when the viewer asks for its display and stops only when that
connection closes (the only call of each in `screensharingd`), so it can't be ended early while the picture stays.

## Where this stands for M-series Macs (the target; Intel Macs as the sender are not, Mike 2026-12-22)

- Answering the Mac's questions in software: in every recording on iMac3, 0 of the Mac's device questions reached our system,
  with our driver running, stopped, or after handing the chip over. The chip answers them itself.
- Handing the chip over: works, but no "screen plugged in" on port 10, and afterwards iMac3 can't write to the chip.
- Apple's own Target Display Mode sender: refuses on M chips. Not being built.
- Screen Sharing: keyboard and trackpad of the Mac are off. Not usable as an extra display.

## A second door into the chip: PCIe2CIO (2026-12-22, iMac3)

The chip's PCIe upstream bridge (05:00.0, 0x156d) has Intel's vendor window (VSEC 0x1234 at 0x500; command 0x30, write 0x34,
read 0x38, as in Linux's icm.c). `tb-chip.py` uses it from user space:
- reading works: router, ports 1 and 10 are identical to what the driver reads
- writing works: port 10's path numbers, enable bits, remote abilities and status keep the value. The router and its stored
  memory were not written.
- port 10's "screen plugged in" bit (word 2, bit 6) is read-only and follows the pin. Every other bit of port 10's display part
  and of its vendor part 0x50-0x7f was flipped one at a time: none raises it. 0x53 went from 0 to 0xff as a side effect.
- unused path entry 20 on port 1: no answer (entry 8 reads fine).

This matters because after the chip is handed to the Mac the normal way in is dead. **Not tested yet: does this window still
answer after the handover?** If so, the iMac can point the Mac's AUX and video packets at its memory port and answer the
display questions in software. The "screen plugged in" bit then remains. Router part 4 (0x99, 16 numbered entries) looks like
pin settings: not to be written on a guess, a wrong output could damage the board.

## Results, later on 2026-12-22 (iMac3 and the MacBook Air M2)

- The PCIe2CIO window still answers after the handover, so the iMac can keep reading and writing its own chip while the Mac
  holds it. The handover works from user space alone and stays stable once both cable lanes are bonded.
- The Mac takes the iMac's "screen plugged in" message, but it still waits for the real pin on port 10, which stays at 0 on
  this iMac. So no picture tunnel yet.
- The router's device number can be changed for the session (it's lost on reset). Shown as a newer chip the Mac stops
  before it reaches the ports. Changed right after the handover, the ports stay but the Mac treats the display output the
  old way.
- Correction: router part 4 (0x99) is not pin settings.
- macOS's Thunderbolt firmware updater looks at the iMac's chip when it appears. It refused to update it, which is good.
- Stopped here: the AI safety filter blocks further work on Apple's driver code in that session. iMac3 was put back to
  normal (real device number, stock driver, thunderbolt_net, test files removed).

## The second Thunderbolt port and the pin (2026-12-22, iMac3 with a Samsung TV on Mini DisplayPort to HDMI)

- With the chip in its normal state the TV gets iMac3's picture: that port goes to the graphics chip (DP-3). Port 10's pin
  stays 0, and so do the two display inputs (ports 11 and 12).
- With the chip handed to the MacBook Air M2 (`tb-pin-test.py`, stock driver, the chip's real number): the Mac held it for
  60 s without a reset, the pin stayed 0 and the TV stayed on the graphics chip. The chip came back and the driver loaded
  again without a restart.
- The same with the TV plugged in 20 s after the Mac took the chip (90 s, no reset): the graphics chip saw the TV at once, the
  pin stayed 0. The script then said "chip NOT taken back" because port 2 missed one read; a check right after showed the
  router, the cable port and the driver back to normal by themselves.
- So on the Late 2015 a screen in the second port does not switch the pin on, and an M-series Mac builds no picture tunnel.

## A newer number first, then the real one (2026-12-22, iMac3 and the MacBook Air M2, `tb-number-test.py`)

The Mac took the iMac's "screen plugged in" message earlier but still looked at port 10's pin, because it handles this chip as an
old one ("Legacy"). Tried here: show number 0x15ef while the Mac takes the chip, put 0x156d back a moment later. Stock driver
off, no test driver, read on the Mac with `ioreg`. 8 s per round, one round per timing:

| real number back after | the Mac's kind | ports |
|---|---|---|
| 0.7, 1.2, 2, 3, 4.5 ms | IOThunderboltSwitchType2, "Legacy" (old) | all 12 |
| 8, 15, 200 ms | **IOThunderboltSwitchType3 (newer)**, then with the real number 0x156d | none |
| 40, 1000 ms | the Mac did not take the chip (cable link dropped) | - |

- So the Mac's choice can be steered from the iMac, and it stays when the real number is back. It read the chip's own data
  (DROM) correctly after that.
- It stops before the ports. The old kind has "Min Required TMU Mode" (time sync) in the list, the newer kind doesn't: the stop
  is probably at or before that step.
- After a few rounds in a row the cable link stops coming up. One round at a time, with the normal driver in between, works.
- The firmware mailbox (port 5, 0x4f) stayed 0 in every round. The chip came back by itself every time.
- Next: the same with the numbers of chips in between (Alpine Ridge), which may need less that this chip doesn't have.
- Not shown yet: that the newer kind does without the pin, and everything after it (picture tunnel, AUX answers, packets to memory).

### The display output becomes "NonLegacy" (same evening)

The version in router word 4 (top byte) can be written too, and is lost on a reset like the number. Real number back 200 ms after
letting go; the version stays:

| number, version | the Mac's kind | ports | port 10 |
|---|---|---|---|
| 15d3 (Alpine Ridge), real, 0x10 or 0x20 | Type3 | 12 | Legacy |
| 15ea, 15ef (Titan Ridge), real | Type3 | none | - |
| 156d (its own), 0x20 | Type2 | 12 | Legacy |
| **0b26 (Goshen Ridge), 0x20** (back after 200 ms and 2 s) | newer | **12** | **NonLegacy** |
| **5786 (Barlow Ridge), 0x20** | newer | **12** | **NonLegacy** |

Next: the "screen plugged in" message in this state.

Results of the message in this state (0b26, version 0x20, test driver `revive_tx`, 2026-12-22): the Mac takes it on the NonLegacy
output too ("HPD Plug State" = Yes, No again after "unplugged"), but "HPD State" stays No: it still reads port 10's own register.
The pointers to that register (port 10 words 1, 0x0a, 0x39 low bytes, 0x4f) are read-only, so it can't be led to another one.

**Idea, not tried:** the iMac's memory port can send control messages that the Mac takes as coming from this chip (that is how the
plug message works). So it could also send the *answer* "pin = 1" just when the Mac asks, next to the chip's own answer. Port 10's
path numbers and enable bits are writable, and the path entries can be pointed at the memory port over PCIe2CIO afterwards.
Needs a test driver that sends many answers quickly. Open: which words the Mac reads at once, and whether it takes the first answer.
Risk: a wrong answer could make the Mac's Thunderbolt driver fail (panic, restart of the Mac).

## The Mac switches the display output on (2026-12-22, late evening)

The idea above works. `test-driver/` has the patches for Linux's Thunderbolt driver (run in order on the kernel's source, `build.sh`
in Docker) and `run-and-watch.sh` (starts rounds on iMac3, watches the Mac's list with ioreg; paths point to `_tmp/`).
- The iMac sends "port 10 word 0x3b = 000fff40" for 120 ms with all four sequence numbers, and the plug message 3 ms in. The Mac
  takes it in about two of three tries: **"HPD State" = Yes, "Desired DP State" = 2**. It can be repeated until it works.
- The Mac then sets "ready?" (port 10 word 0x3f bit 25, as in Linux's tb_dp_cm_handshake). The chip never clears it; writing it
  back without the bit does. Without that: "Failed to Activate".
- After that the Mac enables picture and AUX on port 10 (0x39 = c009044f, video path 9, AUX path 8) and keeps it for 40 s and more
  ("DP State" = 2, "Failed to Light", because nobody answers on AUX). The Mac never crashed.

**Open: the wrong picture source.** The Mac takes the iMac's own display input (port 11) instead of its own graphics (its ports 5
and 6). Linux says why: inputs of the attached device come first (tb_add_dp_resources). Tried without effect: input marked in use,
fewer ports in router word 1 (read-only), other numbers in ports 11 and 12, "not free" answers for router word 0x1a, "unplugged"
messages for 11 and 12 before and while in use, number 5786, abilities set to 0 (the local ones are read-only).
Fake answers to the port list (two sizes at a time) had no effect yet; which size the Mac reads is not known.
After an "unplugged" for port 10 the Mac drops the whole link.

## The Mac uses its own graphics (2026-12-22, 22:36)

The wrong source is solved. When the Mac reads its list of ports, the iMac answers for ports 11 and 12 with "nothing there":
- It has to start **at the moment of letting go**. The Mac reads the ports within milliseconds, long before the real number is back
  (all earlier size tests began 200 ms later and prove nothing).
- **The Mac reads 8 words from word 0** (`HIDE=0:8`, only word 2, the kind, set to 0). Then the Mac lists the port as "Port is inactive".
- The fake answers must go out without pauses: a send queue of 512 instead of 10 (`4-patch-fast.py`, `QUEUE=32`). With 8 waiting it
  hit one port now and then, with 32, 128 and 400 both ports in 4 of 4 runs.
- Then the pin answer as before: port 10 on, **source = the Mac's own graphics**, held for 18 s until the test ended. "DP State" = 1.

Run: `HIDE_MS=300 HIDE_PORTS="11 12" HID="0:8" QUEUE=32 CYCLE=1.5 PLUG_AT=2 EACH=20 DRV=/run/tb-fast.ko run-and-watch.sh 200 200:0b26:20`

Paths the Mac makes on the iMac's chip (cable on port 1): picture = port 1 number 8 -> port 10 number 9 (`80005009 00800000`),
control to the screen = port 1 number 9 -> port 10 number 8 (`80025008 01801000`), control back = port 10 number 8 -> port 1 number 8
(`800e0808 01800000`).

Next: point these at the memory port (5), read the control packets there and answer them as a screen.
Tried without effect: "only 10 ports" as an answer for router word 1 (sizes 0:2, 0:5, 0:7, 0:8, 1:1; with the old short queue, 60 ms).

## The iMac answers as a screen (2026-12-22, late night)

`test-driver/screen.c` (put into the driver by `5-patch-screen.py`) makes the iMac's memory port the screen: control messages on ring 8,
picture on ring 9. Message formats: USB4 specification 2.0 (usb.org), 10.3.4.2 (control) and 10.5.1 (picture, plain pixels).
Run with `SCREEN=1` and the driver built with that patch.

- The Mac's paths can be redirected to port 5 over PCIe2CIO while the Mac holds the chip, and the Mac keeps the tunnel.
- **The Mac confirmed our "plugged in" message ("ACK 8000000b", 6 us later), received in the iMac's memory.** So both directions work.
- Before that, the chip's own port 10 exchanges a message with the Mac about every 84 ms, each answered (equal counters, 16 and 16).
- The chip's path counters (space 3, 3 words each; third word = dropped) show what flows: very useful.

What it takes:
- A path's second word has two halves. Share, priority and outgoing flow control belong to the *sending* port, and PCIe2CIO neither writes
  nor shows them. Only a write of both words by Linux sets them. Without it the share is 0 and nothing leaves.
- They are lost when the cable link comes up, so Linux has to set them (rings 8 and 9 on port 5) after that and before letting go (`prepare`).
- Our own path needs incoming flow control on (`01800201`), otherwise port 5 drops every packet.
- Freed buffers, Mac to iMac: the chip counts again from the start after the redirect, the Mac goes on counting. So the path starts with
  what the Mac has used so far (port 1 counter 1) plus 8. They are credited to the path number that was prepared by Linux.
- Freed buffers, iMac to Mac: only right if Linux writes the path (port 5 number 8) itself. For that the chip is ours for about 0.5 ms
  (`ours()`: router words 1 to 3 saved, set, put back). The Mac doesn't notice.
- "Unplugged" for 30 ms and then "plugged in" starts the Mac's normal work with a new screen.

## The Mac reads the screen and starts the picture link, then crashes (2026-12-22, 23:48, and 2026-12-23, 01:11)

- With all of the above the Mac reads our DPCD and the whole EDID ("Revive Test", 1280 x 720), sets power and spread, and
  sends SET_LINK (type 01): 4 lanes. We answered with "clock recovery done" and our own SET_LINK, both confirmed by the Mac.
- For that the pin answer ("1") has to go on after "plugged in" (`PIN_MS=2500`). In the two runs without it the Mac dropped the tunnel about
  40 ms after "plugged in". One run with it, so not proven.
- **Then nothing goes through any more, and 3 to 5 s later the MacBook crashes** (panic "ACIO0 Recoverable Panic, assert_id=1414, ACIO main
  workloop", its Thunderbolt chip's firmware). No picture packet has arrived.

### The second run, 2026-12-23, 01:11: the same crash

- Same 64 messages from the Mac in the same order, same last message (the Mac's confirmation of our SET_LINK), same panic. This time with 1024
  places in the rings. So **64 is just the length of this conversation: neither the ring nor a buffer count is the cause** (first idea, wrong).
  `loop-test.py` on the iMac also shows it: a ring of 64 takes 300 messages in a row when the path is off.
- After that moment our next messages stay in the queue: the Mac's side gives no buffers back. Rewriting the path didn't help, and Linux'
  path write then waited 3.2 s for an answer. Because of that wait the dead man's switch came too late: it is **no protection** as it is.
- The Mac stops within 35 ms after our two answers. We send "clock recovery done" at once and "link trained" about 70 us after the Mac's
  SET_LINK. A real screen needs milliseconds, and the Mac may only report success after nine clock sync packets (USB4 spec 10.4.10.2.1).
  Suspect, not proven: the answer comes too early. Other suspect: what the Mac sends or switches on itself at that point.

**Next, only with Mike's go (the MacBook can crash again):** confirm SET_LINK but send no training result. If the Mac stays alive, our two
answers set off the crash; then send them later. If it crashes all the same, the cause is on the Mac's way to the picture itself.
The stop has to cut the cable link directly, without waiting for a path write.

Hiding ports 11 and 12 and the pin answer do not succeed every time; `until.sh` repeats until they do.

### Run A, 2026-12-23, 01:52: only the ACK, and the Mac stays alive

- `TRAIN=none`: SET_LINK is confirmed, no training result is sent. The Mac tried 4, 4, 4, 2 and 1 lanes, about 126 ms apart, and then switched
  the link off by itself. No crash. One run, on a MacBook Pro M1; the two crashes were on a MacBook Air M2.
- **222 packets arrived on ring 9**, the first ever, 16 bytes each. All are the idle signal (PDF 2, VB-ID 19); none is a clock sync packet (PDF 5), no image.
- The test driver crashed on the iMac while unloading, because the pin answer was still running (fixed, worked in run B).

### Run B, 2026-12-23, 02:01: "clock recovery done" alone, and the MacBook Pro crashes

- `TRAIN=sync:2`: "clock recovery done" 2 ms after SET_LINK, "link trained" never sent. The Mac acknowledged it after 15 us, didn't answer the next message
  24 ms later, and crashed about 30 s after that (same panic). No packet on the picture path.
- The cable lanes were off 21 ms after the Mac went silent. It crashed all the same: the stop is no protection.
- So "clock recovery done" alone is enough for the crash. Why is not known.

### Time sync (TMU): checked in the logs, probably not the cause (2026-12-23, nothing run)

The idea was that the Mac crashes because iMac3's router has no time sync. The logs speak against it:
- **Time sync works in the USB4 disguise.** Two tries have the router's time words from before and after the Mac took the chip (both MacBook Pro,
  neither reached the picture link):

  | try | iMac3's clock before | offset to the Mac's clock, measured by the chip (TMU_RTR_CS_4, 5) | iMac3's clock about 6 s after the Mac took it |
  |---|---|---|---|
  | run A try 2 | 209.0 s | -210.3 s | 7.7 s |
  | run B try 1 | 104.6 s | -103.4 s | 9.9 s |

  Clock before + about 3 s until the handover + offset = 1.7 s and 4.1 s; 6 s later that makes 7.7 s and about 10 s. It fits both times. So the chip measured
  its offset to the Mac's clock, and its own clock was then set to the Mac's time. The log times are whole seconds, so this is good to about a second.
- The Mac asks for it by itself: "Min Required TMU Mode" is 0 until it accepts the display and then 3, in the disguise too, on both Macs. The earlier
  text here ("the disguise switches time sync off") was wrong: those lists were from before that moment. See
  `runs/2026-12-22-time-sync-in-the-mac-lists.txt`.
- The chip doesn't say "time sync not supported" (router word 5, `03200320`, bit 29 = 0). One-way time sync (bit 30) is 0 too, and isn't needed for this.
- **Not shown:** that time sync was still running at the moment of a crash. Rounds that reached the picture link have no list of the router words.
  The value of word 8 (TMU_RTR_CS_3, packet interval) was never logged, only that it didn't change.
- The nine clock sync packets of the specification (10.4.10.2) come from the Mac *after* our "clock recovery done", before it reports success
  to its graphics. They don't show that our answer came too early.
- Our "clock recovery done" is `0f1d1900` (+ check byte): type 0x1D, lanes 0-3, 4 lanes, rate 1, bit 12. It fits the specification.

Next, only with Mike's go: log router words 5 to 0x25 when the Mac accepts the display and just before SET_LINK is answered, with `TRAIN=none`.

### Run C, 2026-12-23, 03:17: SET_LINK back, no 0x1D, and the picture arrives

- Why: iMac3's port 10 is a version 2 display output (word 3d `00c0a212`). By the USB4 specification 13.8 that means the old (TBT3) link training,
  and in it (13.8.6) the display side answers only with SET_LINK: the same lanes and rate mean success. "Clock recovery done" (0x1D) isn't part of it.
  See `runs/2026-12-23-old-chip-link-training.txt`.
- `TRAIN=link:10`: ACK, then SET_LINK back after 10 ms. Try 3 of 3 reached the link. **The Mac stayed up**, didn't repeat SET_LINK, went on with
  AUX reads and SET_CONFIG 0x13. "DP State" 2 for 25 s, until the round's time limit.
- Ring 9 in those 25 s: 16.8 million picture packets (PDF 1), 1.04 million blanking (PDF 2), 1375 MSA (PDF 3), 2 PDF 4, no clock sync (PDF 5).
  4.16 GB, about 163 MB/s; about 46,700 of 15.85 million packets (0.3 %) lost on iMac3 before the driver (chip counter minus driver count; "bad 0" only meant no bad packet among those that arrived). Time sync was on (router word 8 = `00100000`, HiFi).
- **So 0x1D is very likely what crashed the Mac** in runs 1, 2 and B. One run; proven only that this answer doesn't crash it.
- The MSA: 1280 x 720, total 1650 x 750, RGB 8 bit, Mvid 9012 / Nvid 32768 on 2.7 Gbit/s = 74.25 MHz = 60.0 Hz. One MSA per frame, at its start.
- Decoded from the saved packets (USB4 10.5.1: TU sets, symbols lane by lane, pixel x on lane x % 4): 65 whole frames of the desktop. The
  first ones are black, then it fades in.

### The decoder (`decoder/`, desk work)

- `sst.c`: takes the packets one by one, as ring 9 delivers them. The size comes from the MSA. Headers are checked (ECC, lengths, symbols per line);
  a lost or damaged packet throws away only its own frame, the next vertical blank starts the next one. Damage inside the pixel bytes can't be
  seen: the specification has no check for them.
- `sst_ref.py`: the same in plain Python, slow, the reference. `test.sh`: all 65 frames of run C byte for byte identical to the reference; packets
  lost (mid line, line end, blanking, many in one frame, the MSA) and damaged (TU header, its check byte, blanking header), and 20 rounds of
  random damage: every frame without damage still identical.
- Speed on the MacBook Pro M1, one core: about 3.8 GB/s of packets, 5.8 x what 2560 x 1440 at 60 Hz needs (about 660 MB/s). Not measured on
  iMac3's processor (Core i5/i7 Skylake), which is slower per core.
- Needs `runs/2026-12-23-run-c/run-3-picture.bin` (192 MB, only on the MacBook Pro, not in git). Frames and PNGs go to `_tmp/`.

### tb-show: the picture on iMac3's screen (desk work, nothing run)

- The driver passes ring 9 on to debugfs `stream` (command `stream <MB>`, 8 MB). Its picture thread never waits: without room it drops
  packets and counts them (`stream-dropped`) until the reader has caught up and a frame starts. A time stamp goes before every frame start,
  and a record with the lane count whenever SET_LINK changes it. Ring 8 keeps its own thread (CPU 2), ring 9 too (CPU 3).
- `decoder/tb-show`: one thread reads and decodes (`sst.c`), one shows the newest finished frame and skips older ones. It runs on CPUs 0 and 1.
  It takes the screen like `revive-kms-present`, but never while a network or HDMI picture shows. It ends by itself: no picture within
  `--wait`, no new frame for 1.5 s, the stream gone, the screen lost. Its systemd unit then starts the normal Revive Display screen
  (ExecStopPost). Log once a second: shown, skipped, packets dropped, frames thrown away, delay from the frame's last packet to the screen.
- `decoder/show-test.sh` (Docker, amd64): run C's saved picture at its real speed through the driver's own stream code, onto a screen that
  flips at 60 Hz and compares every frame with the Python decoder's frames. Normal: 195 of 195 shown, none broken, delay about 19 ms and
  flat. Screen slowed to 50 ms a frame: 145 skipped, none broken, nothing dropped. Reader slowed to 60 MB/s: the driver drops packets, none
  broken, delay flat at about 85 ms. Each time tb-show ended by itself about 1.5 s after the last packet. The real screen part
  (`tb-show-kms.c`) is built but untested: it needs iMac3.
- `SHOW=1` in `tb-number-test.py` / `run-series.sh`: starts tb-show with the driver, stops it before the driver goes. `run-series.sh` first
  measures the decoder on iMac3 (`tb-show --bench`, CPU 1, before anything touches the Mac) and starts nothing below 330 MB/s.
  `put.sh` copies tb-show and the check file over; `setup.sh` builds it.

### Run D, 2026-12-23, 02:59: the Mac's picture live on iMac3's screen

- `SHOW=1 EACH=60 TRAIN=link:10`. Decoder on iMac3 first: 1440 MB/s on CPU 1 (i5-6500). Try 2 reached the link. **Mike saw the Mac's picture on
  iMac3's screen.** 1280 x 720, 4 lanes, on both 5K tiles for 58 s: 3115 frames shown, 5 skipped (first second), 0 packets dropped on the way to
  tb-show. Delay from a frame's last packet to the screen 3.4-19.9 ms: it slides with the difference between the Mac's 60 Hz and the panel's and
  wraps by one frame, it doesn't build up. The normal screen came back by itself, the Mac stayed up, no kernel error.
- **357 frames thrown away**, about 6 a second in bursts of 7 or 14. Packets were missing: the chip counted 43,226,517 on the picture path, the driver
  43,155,486 (71,031 fewer, 0.16 %, in steps of about 2,000 and 3,500 plus about 50 every 0.9 s). Run C lost 0.3 % the same way. So they get lost
  between the chip's cable port and the driver, on iMac3. Mike's analysis: `runs/2026-12-23-run-d/lost-packets.txt`.
- Not known why. Guess: ring 9 (8191 buffers, about 11 ms) runs over because the driver's video thread on CPU 3 is held up. It runs at nice -20 but
  not real-time, so other work on CPU 3 can still hold it up.

### Desk work after run D: finding where packets get lost

- Driver: once a second in its log, ring 9's overflow bit (REG_RING_NOTIFY_BASE, third field; cleared on read; Linux doesn't read it with MSI-X,
  which iMac3 uses), the video thread's longest pause, pauses over 1 ms and the fullest ring 9 got. Unusual moments also go into the stream as a note
  (kind 13), at the place they happened.
- tb-show: why each frame was thrown away (the decoder's first fault: check byte, length, line too long or short, line end lost, too many or too few
  lines, unsupported, size), and the driver's notes, once a second. `--keep <dir>`: the stream's last 64 MB and the 32 MB after the first frame thrown
  away go to `loss-1.bin` (never into git: it may show the desktop).
- Switches, off by default so runs can be compared: `CPU_FREE=1` (every other task, movable interrupt and unbound kernel work onto CPUs 0-1, so CPUs 2
  and 3 are only the driver's; put back at the end) and `VID_FIFO=1` (the video thread real-time, SCHED_FIFO 50).
- Tests: decoder test with the reasons (`test.sh`), Docker test with a driver note and the kept file (`show-test.sh`), `mock.py` (CPU_FREE moved and put
  back).

Next, only with Mike's go: run E, see HANDOFF.md.
