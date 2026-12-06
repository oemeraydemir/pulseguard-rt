# Community Choice — honest promotion drafts (English)

Community Choice is decided by votes during the public voting window listed on the Devpost page. Share the project
where people who care about real-time and safety software already are. Do not buy, trade or automate votes, and do
not ask people to vote for something they have not looked at; follow the Devpost rules.

## Short post (LinkedIn / X / Mastodon)

I built PulseGuard RT for the QNX Global Hackathon: an independent protective control path for a robotic cell on
QNX 8.0. Five native processes, a kernel-bounded SAFE_STOP/ACK handshake, a fail-closed latch — and a repository that
states plainly what it does not prove (no physical PLC, no hard-real-time guarantee, no certification).
Code (MIT), demo video and a runnable codelab: https://github.com/oemeraydemir/pulseguard-rt
#QNX #RealTime #Robotics #FunctionalSafety #Hackathon

## Longer post (QNX community forum, Reddit r/embedded or r/robotics, Hacker News "Show HN")

Title: Show: an independent protective path on QNX 8.0 where the kernel bounds the stop handshake

The question we started with: what if the stop decision of a robot cell lived in its own processes, on its own
message channels, and everything else — PLC, telemetry, 3D view, AI advice — could only observe?

What is in the repo: five QNX 8.0 processes using native message passing, pulses, kernel-enforced `TimerTimeout`
before each blocking send, `COIDDEATH` peer-death handling and opt-in `SCHED_FIFO`; a native C virtual PLC over
Modbus TCP that confirms the stop; a Godot cockpit that is read-only by construction; and an evidence pipeline that
binds results to the exact source tree. File-and-line references for every QNX API are in
`docs/QNX_TECHNOLOGY_EVIDENCE.md`.

What it is not: there is no physical hardware, timings come from a VM, and nothing here is certified.
Feedback on the `safe_state_manager` design is very welcome.
https://github.com/oemeraydemir/pulseguard-rt

## Where to post (real communities, one honest post each)

- QNX community / developer forums and the hackathon's own channels
- Reddit: r/embedded, r/robotics, r/QNX (read each subreddit's self-promotion rules first)
- Hacker News "Show HN" (the title must describe what it is, not ask for votes)
- LinkedIn and X with the demo video attached
