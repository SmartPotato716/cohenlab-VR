# ViRMEn with Luminos

From the ViRMEn repository root, load an existing experiment MAT file and pair its worlds with the Luminos task. Use a second MATLAB session for the protocol client.

~~~matlab
addpath(genpath(pwd));
worldFile = fullfile(pwd, 'experiments', 'LinearTrack_BH_20230417.mat');
data = load(worldFile, 'exper');
exper = data.exper;
exper.experimentCode = @luminosTask;
exper.userdata = struct('worldMatPath', worldFile, 'simulate', true);
exper.run();
~~~

Simulation uses the arrow keys for movement and **L** for a lick. Escape closes the window, ends an active recording, and releases the server. For treadmill operation, set **simulate** to **false** and select **@moveWithEncoderDisplacement**. Legacy experiment code still selects **Rig** and retains its binary log format.

Run **testLuminosProtocol** in the second session to exercise the socket with keyboard movement. Run **testLuminosProtocol(true)** with port 5001 free for the headless loopback test, which drives task frames directly. Both print received lines and the path to the test logs.

## Geometry export

~~~matlab
exportWorldGeometry(worldFile, 'track.json');
~~~

The JSON lists worlds in experiment order. Each contains **walls** and **floor_outline** as arrays of **[x1, y1, x2, y2]** segments, **start_location** as **[x, y, z, theta]**, and the y extent in **track**. The floor outline comes from the lowest horizontal mesh. Pass a third argument such as **'cm'** when the world is known to use those units.

## Recording and hardware

Luminos connects to ViRMEn on port **5001**. Send **config** first, then the JSON **start** with the acquisition folder and UTC timestamp. A bare **start** or **stop** also works. Keep the connection open between recordings or reconnect after a drop. The task logs and runs locally while disconnected. A recording without rules has no reward zones. A rule change during a recording takes effect on the next lap. Samples carrying events bypass stream decimation.

The treadmill encoder uses **ctr0** on the device selected by **daq_device** in the Luminos VR Task tab. To change the startup default from **Dev3**, set **exper.userdata.daqDevice** to your NI device name before running. A config that omits **daq_device** uses this startup device. **valve.device**, **lick.device**, and **visual_stim.device** can each override the device for their own line. Change the treadmill device between recordings. ViRMEn rejects a device change during a recording and records the active device in **session.json**.

Recording files are **config.json**, **session.json**, **samples.csv**, and **events.jsonl** under the acquisition folder's **virmen** subfolder. A missing or inaccessible acquisition folder uses **virmenLogs** under the current directory, grouped by UTC date. If a folder has prior logs, the next recording gets a timestamped subfolder. The legacy binary log can still be opened by the original replay code.

Configure the following against the actual rig before enabling hardware use.

- **lick** starts with an empty channel. Set **device**, **channel**, **kind**, and **invert** after confirming the detector channel and polarity. Analog detection uses **threshold_v** and **hysteresis_v**. For a digital detector, an optional **counter** counts short pulses between frames. Counter input uses the detector's active edge and needs a clean signal or hardware filtering. Frame-sampled detection uses **debounce_s**.
- **visual_stim.enabled** defaults to **false**. Visual zones still report stimulus events. Set **device** and **channel** after confirming a free TTL line and verify pulse timing on the rig.
- **valve** defaults to **ao0** on **daq_device**. The output-only acquisition queues a finite 1 kHz waveform that ends at 0 V. The software refuses a pulse if the DAQ cannot start finite output. Verify actual valve timing and calibrate pulse duration to water volume on the rig.

## Protocol questions

MathWorks documents **writeline** as synchronous. The server uses a short write timeout and suspends streaming after a write failure until reconnection. A strict render-loop deadline would require an asynchronous transport. Fractional lap selection is exposed as a **lap_draw** event in the frame sample. Should the Luminos tab display those draws?
