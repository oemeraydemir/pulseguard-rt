# Demo narration (English, 2:55)

Rules from the Devpost page: under 3 minutes, public on YouTube, shows the project on the platform it targets, no third-party
trademarks, no copyrighted music. Only the first clip may be AI-generated; every other shot must be a real recording.

Do not say: hard real-time, microseconds, physical PLC, Hypervisor ran, certified, all 15 components complete.
(Simulation is the intended scope of a hackathon build; say it once, calmly, and move on.)

| Time | Picture | Narration |
|---|---|---|
| 0:00-0:20 | On screen: AI-generated factory clip (no music, no logos), robot arm, operator screen freezes. | A robot arm does not stop because a screen froze. It stops because something decided to stop it. What if that something fails too? |
| 0:20-0:35 | Title card: PulseGuard RT, QNX 8.0. | PulseGuard RT puts the stop decision on QNX, in its own processes, where the PLC, the network and the dashboard cannot overrule it. |
| 0:35-0:55 | Architecture diagram; the five processes light up one by one. | Five native QNX processes. One protective authority. Everything else only observes. |
| 0:55-1:20 | REAL terminal on the QNX 8.0 guest: uname, pulseguard_ctl.sh up, pidin showing five processes. | This is a QNX 8.0 guest. Built with qcc from the SDP. Five real processes talking over QNX message passing. |
| 1:20-1:50 | REAL: inject a sensor fault; manager log shows SAFE STATE ACTIVATED, SAFE_STOP, ACK RECEIVED; cockpit turns red. | We inject a fault. The manager latches, sends SAFE_STOP, and waits for the actuator's acknowledgement. The wait is bounded by a kernel timeout. |
| 1:50-2:10 | REAL: close the cockpit; the cell keeps running and stays stopped. | Close the dashboard. Safety does not depend on it. |
| 2:10-2:30 | REAL: RESET refused before CLEAR, accepted after; receipt-drop case reasserts SAFE_STOP once. | Reset is refused until the condition clears. If an acknowledgement is lost, the system fails closed. It never invents one. |
| 2:30-2:45 | REAL: native virtual PLC on the guest, holding register 5 equals 1, motion 0. Then replay page with the SIMULATION banner. | A native C virtual PLC on the same guest confirms the stop. Incidents can be replayed, labelled as simulation. |
| 2:45-2:55 | Text on screen: Built for QNX 8.0 on a guest VM, simulated plant. Next: real-time hardware. Repo URL. | Everything you saw ran on QNX 8.0, with a simulated plant. The next step is a real-time board. The code is open source. |

Recording checklist: one take of the terminal and cockpit, cut afterwards; label each real shot on screen
(`QNX 8.0 guest`, `SIMULATION`); export 1080p; upload as Public.
