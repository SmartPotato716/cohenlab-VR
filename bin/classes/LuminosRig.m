classdef LuminosRig < handle
    properties
        shouldTerminate = false
        shouldResetPosition = true
        latestEncoderReading = 0
    end

    properties (SetAccess = private)
        server
        isAcquiring = false
        simulate = false
        moveSession
        waterSession
        rules
    end

    properties (Access = private)
        clock
        initialDevice
        visualSession
        visualTimer
        scan = []
        counterPrevious = NaN
        lickLevel = false
        licking = false
        lastLick = -inf
        lickTotal = 0
        simulatedLickHeld = false
        inputsChanged = true
        encoderNeedsBaseline = true
        pulseTimes = []
        valveUntil = -inf
        requests = {}
        inputBytes = uint8([])
        frameEvents = {}
        rewardStarted = false
        sampleRequested = false
        streaming = false
        lastIdle = -inf
        pendingRules = []
        worldTrack
        metadata
        startedAt = 0
        frame = 0
        trial = 0
        distanceBase = 0
        lapOrigin = 0
        zoneState
        logFolder = ''
        samplesFile = -1
        eventsFile = -1
        configHistory = {}
        lastFlush = 0
        sampledLicks = 0
    end

    methods
        function obj = LuminosRig(options)
            if nargin > 0 && ~isempty(options)
                if islogical(options) && isscalar(options)
                    obj.simulate = options;
                elseif isstruct(options) && isfield(options, 'simulate')
                    validateattributes(options.simulate, {'logical'}, {'scalar'});
                    obj.simulate = options.simulate;
                end
            end
            obj.clock = tic;
            obj.server = tcpserver(5001, 'Timeout', 0.05, ...
                'ConnectionChangedFcn', @(src, ~) obj.connectionChanged(src));
            configureTerminator(obj.server, 'LF');
            configureCallback(obj.server, 'terminator', @(src, evt) obj.readFcn(src, evt));
        end

        function initializeDaq(obj, deviceName)
            obj.rules = luminosRules(struct, obj.worldTrack, deviceName);
            obj.initialDevice = obj.rules.daq_device;
            obj.configureHardware(obj.rules, []);
            obj.resetLap();
        end

        function initializeTask(obj, vr)
            world = vr.worlds{vr.currentWorld};
            y = [world.surface.vertices(2, :), world.startLocation(2)];
            obj.worldTrack = [min(y), max(y)];
            if obj.worldTrack(1) == obj.worldTrack(2)
                obj.worldTrack(2) = obj.worldTrack(1) + 1;
            end
            obj.lapOrigin = world.startLocation(2);

            data = vr.exper.userdata;
            source = '';
            if isstruct(data) && isfield(data, 'worldMatPath')
                source = char(data.worldMatPath);
            end
            versionInfo = load(fullfile(fileparts(which('virmen')), 'bin', 'gui', 'virmenVersion.mat'));
            distancePerTurn = [];
            if isfield(vr.exper.variables, 'distancePerTurn')
                distancePerTurn = str2double(vr.exper.variables.distancePerTurn);
            end
            host = getenv('COMPUTERNAME');
            if isempty(host)
                host = getenv('HOSTNAME');
            end
            obj.metadata = struct('world_mat_path', source, 'experiment_code', ...
                func2str(vr.exper.experimentCode), 'rig_class', class(obj), ...
                'host', host, 'matlab_version', version, ...
                'virmen_version', versionInfo.virmenVersion, ...
                'distancePerTurn', distancePerTurn, 'encoder_cpr', 5000);
        end

        function readFcn(obj, src, ~)
            try
                count = src.NumBytesAvailable;
                if count == 0
                    return
                end
                bytes = read(src, count, 'uint8');
            catch
                return
            end
            obj.inputBytes = [obj.inputBytes, bytes(:)'];
            first = 1;
            for last = find(obj.inputBytes == 10)
                line = native2unicode(obj.inputBytes(first:last-1), 'UTF-8');
                obj.queueLine(strtrim(line));
                first = last + 1;
            end
            obj.inputBytes = obj.inputBytes(first:end);
        end

        function queueLine(obj, line)
            request = struct('cmd', '');
            if ismember(line, {'start', 'stop'})
                request.cmd = line;
            elseif startsWith(line, '{')
                try
                    request = jsondecode(line);
                    assert(isstruct(request) && isscalar(request) && isfield(request, 'cmd') ...
                        && ischar(request.cmd) && isrow(request.cmd), 'Invalid command object.');
                catch
                    request = struct('cmd', '');
                end
            end
            if ~ismember(request.cmd, {'start', 'stop', 'quit', 'config', 'reward', 'set_enabled', 'ping'})
                fprintf('LuminosRig ignored line: %s\n', line);
                return
            end
            request.received = toc(obj.clock);
            request.receivedUtc = obj.utcNow();
            obj.requests{end+1} = request;
        end

        function recordMovementScan(obj, scan)
            obj.scan = scan;
            if obj.encoderNeedsBaseline || obj.shouldResetPosition
                obj.latestEncoderReading = scan(1);
                obj.encoderNeedsBaseline = false;
            end
        end

        function vr = step(obj, vr)
            % Handle commands in order even when several sessions share one TCP connection.
            requestsThisFrame = obj.requests;
            obj.requests = {};
            for k = 1:numel(requestsThisFrame)
                request = requestsThisFrame{k};
                switch request.cmd
                    case 'start'
                        if ~obj.isAcquiring
                            if ~isfield(request, 'folder') && k < numel(requestsThisFrame)
                                next = requestsThisFrame{k+1};
                                if strcmp(next.cmd, 'start') && isfield(next, 'folder')
                                    next.received = request.received;
                                    next.receivedUtc = request.receivedUtc;
                                    request = next;
                                end
                            end
                            obj.startSession(request, vr);
                        end
                    case 'stop'
                        if obj.isAcquiring
                            obj.finish(vr);
                        end
                    case 'quit'
                        obj.finish(vr);
                        obj.shouldTerminate = true;
                    case 'config'
                        obj.receiveConfig(request);
                    case 'set_enabled'
                        obj.setEnabled(request);
                    case 'reward'
                        pulse = min(0.015, obj.rules.valve.max_pulse_s);
                        if isfield(request, 'pulse_s')
                            pulse = request.pulse_s;
                        end
                        obj.reward(pulse);
                    case 'ping'
                        obj.sampleRequested = true;
                end
            end

            world = vr.worlds{vr.currentWorld};
            previousY = vr.position(2);
            resetPosition = obj.shouldResetPosition;
            if resetPosition
                vr.position = world.startLocation;
                vr.dp(:) = 0;
                obj.lapOrigin = vr.position(2);
                previousY = vr.position(2);
                obj.shouldResetPosition = false;
            else
                % The engine applies dp after runtime. Sample the position it will render.
                vr.position = vr.position + vr.dp;
                vr.dp(:) = 0;
            end

            edges = obj.readLicks(vr);
            obj.sampledLicks = edges;
            track = obj.rules.track;
            if ~resetPosition && vr.position(2) < track.start_y
                vr.position(2) = track.start_y;
            end
            if obj.isAcquiring
                obj.frame = obj.frame + 1;
                obj.lickTotal = obj.lickTotal + edges;
                for k = 1:edges
                    obj.emit('lick');
                end
                obj.evaluateZones(previousY, min(vr.position(2), track.end_y), edges);
            end

            if ~resetPosition && vr.position(2) >= track.end_y
                if obj.isAcquiring
                    obj.exitZones();
                    obj.distanceBase = obj.distanceBase + track.end_y - obj.lapOrigin;
                    obj.trial = obj.trial + 1;
                    obj.emit('teleport');
                    obj.applyPending(obj.frame);
                    obj.resetLap();
                end
                vr.position(2) = obj.rules.track.teleport_to_y;
                obj.lapOrigin = vr.position(2);
            end
            vr.trialNumber = obj.trial;
            obj.publish(vr);
        end

        function reward(obj, pulse)
            if nargin < 2
                pulse = min(0.015, obj.rules.valve.max_pulse_s);
            end
            [delivered, reason] = obj.startValve(pulse);
            event = struct('zone', '', 'mode', 'manual', 'delivered', delivered, ...
                'pulse_s', pulse, 'probability', 1);
            if ~delivered
                event.reason = reason;
                obj.emit('reward', event);
            else
                obj.emit('reward_manual', event);
            end
        end

        function finish(obj, vr)
            obj.lowerOutputs();
            if obj.isAcquiring
                obj.frame = obj.frame + 1;
                obj.exitZones();
                obj.emit('session_stop');
                obj.sampledLicks = 0;
                obj.publish(vr);
                obj.isAcquiring = false;
                obj.closeLogs();
                obj.applyPending(0);
            end
        end

        function abort(obj, vr, message)
            try
                obj.emit('error', struct('message', message));
                obj.finish(vr);
            catch err
                warning('LuminosRig:Shutdown', '%s', err.message);
            end
        end

        function delete(obj)
            obj.lowerOutputs();
            obj.closeLogs();
            if ~isempty(obj.server) && isvalid(obj.server)
                configureCallback(obj.server, 'off');
                obj.server.ConnectionChangedFcn = [];
                delete(obj.server);
            end
        end
    end

    methods (Access = private)
        function connectionChanged(obj, server)
            obj.streaming = server.Connected;
            obj.inputBytes = uint8([]);
            obj.lastIdle = -inf;
        end

        function receiveConfig(obj, request)
            try
                assert(isfield(request, 'rules'), 'Missing rules object.');
                rules = luminosRules(request.rules, obj.worldTrack, obj.initialDevice);
                assert(~obj.isAcquiring || strcmp(rules.daq_device, obj.rules.daq_device), ...
                    'The VR DAQ cannot change during a recording.');
                assert(isempty(rules.lick.counter) || ~strcmpi(rules.lick.device, rules.daq_device) ...
                    || ~strcmp(rules.lick.counter, 'ctr0'), 'ctr0 is reserved for the treadmill.');
                if obj.isAcquiring
                    obj.pendingRules = rules;
                else
                    obj.applyRules(rules);
                end
            catch err
                obj.emit('config_rejected', struct('reason', err.message));
            end
        end

        function applyPending(obj, frame)
            if ~isempty(obj.pendingRules)
                rules = obj.pendingRules;
                obj.pendingRules = [];
                try
                    obj.applyRules(rules, frame);
                catch err
                    obj.emit('config_rejected', struct('reason', err.message));
                end
            end
        end

        function applyRules(obj, rules, frame)
            if nargin < 3
                frame = obj.frame + 1;
            end
            previous = obj.rules;
            if ~strcmp(rules.daq_device, previous.daq_device) || ...
                    ~isequal(rules.lick, previous.lick) || ~isequal(rules.valve, previous.valve) ...
                    || ~isequal(rules.visual_stim, previous.visual_stim)
                obj.lowerOutputs();
                try
                    obj.configureHardware(rules, previous);
                catch err
                    try
                        obj.configureHardware(previous, []);
                    catch restoreError
                        obj.lowerOutputs();
                        obj.shouldTerminate = true;
                        obj.emit('error', struct('message', restoreError.message));
                    end
                    rethrow(err);
                end
            end
            obj.rules = rules;
            obj.emit('config_applied');
            obj.saveConfig(frame);
        end

        function configureHardware(obj, rules, previous)
            rebuildMovement = isempty(previous) || ~strcmp(rules.daq_device, previous.daq_device) ...
                || ~isequal(previous.lick, rules.lick);
            if rebuildMovement
                obj.scan = [];
                obj.latestEncoderReading = 0;
                obj.encoderNeedsBaseline = true;
                obj.counterPrevious = NaN;
                obj.inputsChanged = true;
            end
            if obj.simulate
                return
            end
            if rebuildMovement
                obj.moveSession = [];
                movement = daq('ni');
                addinput(movement, rules.daq_device, 'ctr0', 'EdgeCount');
                l = rules.lick;
                if ~isempty(l.channel)
                    kind = 'Digital';
                    if strcmp(l.kind, 'analog')
                        kind = 'Voltage';
                    end
                    addinput(movement, l.device, l.channel, kind);
                    if ~isempty(l.counter)
                        edge = addinput(movement, l.device, l.counter, 'EdgeCount');
                        if l.invert
                            edge.ActiveEdge = 'Falling';
                        end
                    end
                end
                % Verify the input can be opened before committing the new rules.
                read(movement, 1, 'OutputFormat', 'Matrix');
                obj.moveSession = movement;
            end
            if isempty(previous) || ~isequal(previous.valve, rules.valve)
                obj.waterSession = [];
                output = daq('ni');
                addoutput(output, rules.valve.device, rules.valve.channel, 'Voltage');
                output.Rate = 1000;
                write(output, 0);
                obj.waterSession = output;
            end
            if isempty(previous) || ~isequal(previous.visual_stim, rules.visual_stim)
                obj.visualSession = [];
                s = rules.visual_stim;
                if s.enabled
                    output = daq('ni');
                    addoutput(output, s.device, s.channel, 'Digital');
                    write(output, false);
                    obj.visualSession = output;
                end
            end
        end

        function setEnabled(obj, request)
            if ~isfield(request, 'zone') || ~ischar(request.zone) || ...
                    ~isfield(request, 'enabled') || ~islogical(request.enabled) || ...
                    ~isscalar(request.enabled)
                obj.emit('error', struct('message', 'set_enabled requires zone and enabled.'));
                return
            end
            for k = 1:numel(obj.rules.zones)
                if strcmp(obj.rules.zones{k}.name, request.zone)
                    obj.rules.zones{k}.enabled = request.enabled;
                    obj.saveConfig();
                    return
                end
            end
            obj.emit('error', struct('message', ['Unknown zone: ' request.zone]));
        end

        function startSession(obj, request, vr)
            obj.startedAt = request.received;
            obj.frame = 0;
            obj.trial = 1;
            obj.distanceBase = 0;
            obj.lickTotal = 0;
            obj.lastLick = -inf;
            obj.counterPrevious = NaN;
            obj.inputsChanged = true;
            obj.shouldResetPosition = true;
            obj.configHistory = {};
            obj.zoneState = [];
            obj.openLogs(request, vr);
            obj.isAcquiring = true;
            obj.emit('session_start');
            obj.resetLap();
            obj.saveConfig();
        end

        function edges = readLicks(obj, vr)
            now = toc(obj.clock);
            edges = 0;
            l = obj.rules.lick;
            if obj.simulate
                if vr.keyReleased == 76
                    obj.simulatedLickHeld = false;
                end
                if vr.keyPressed == 76 && ~obj.simulatedLickHeld
                    obj.simulatedLickHeld = true;
                    if now - obj.lastLick >= l.debounce_s
                        edges = 1;
                        obj.lastLick = now;
                    end
                end
                obj.licking = obj.simulatedLickHeld;
                return
            end

            if isempty(l.channel)
                obj.licking = false;
                obj.inputsChanged = false;
                return
            end
            if isempty(obj.scan)
                obj.scan = read(obj.moveSession, 1, 'OutputFormat', 'Matrix');
                obj.latestEncoderReading = obj.scan(1);
            end
            value = obj.scan(2);
            if strcmp(l.kind, 'analog')
                threshold = l.threshold_v + (1 - 2*obj.lickLevel)*l.hysteresis_v/2;
                obj.lickLevel = value >= threshold;
            else
                obj.lickLevel = value ~= 0;
            end
            active = xor(obj.lickLevel, l.invert);
            if ~isempty(l.counter)
                count = obj.scan(3);
                if ~isnan(obj.counterPrevious)
                    edges = mod(count - obj.counterPrevious, 2^32);
                end
                obj.counterPrevious = count;
            elseif ~obj.inputsChanged && active && ~obj.licking && now - obj.lastLick >= l.debounce_s
                edges = 1;
                obj.lastLick = now;
            end
            obj.licking = active;
            obj.inputsChanged = false;
            obj.scan = [];
        end

        function resetLap(obj)
            previous = obj.zoneState;
            state = struct('name', '', 'inside', false, 'entered', -inf, 'licks', 0, ...
                'attemptedVisit', false, 'count', 0, 'last', -inf, ...
                'selected', true, 'draw', NaN);
            obj.zoneState = repmat(state, 1, numel(obj.rules.zones));
            for k = 1:numel(obj.rules.zones)
                z = obj.rules.zones{k};
                state = obj.zoneState(k);
                state.name = z.name;
                if ~isempty(previous)
                    old = find(strcmp({previous.name}, z.name), 1);
                    if ~isempty(old)
                        state.last = previous(old).last;
                    end
                end
                switch z.laps.kind
                    case 'every_n'
                        state.selected = mod(obj.trial, z.laps.n) == z.laps.offset;
                    case 'list'
                        state.selected = ismember(obj.trial, [z.laps.laps{:}]);
                    case 'fraction'
                        draw = rand;
                        state.selected = draw < z.laps.p;
                        obj.emit('lap_draw', struct('zone', z.name, 'trial', obj.trial, ...
                            'draw', draw, 'probability', z.laps.p, 'selected', state.selected));
                end
                obj.zoneState(k) = state;
            end
        end

        function exitZones(obj)
            for k = find([obj.zoneState.inside])
                obj.emit('zone_exit', struct('zone', obj.zoneState(k).name));
                obj.zoneState(k).inside = false;
            end
        end

        function evaluateZones(obj, previousY, y, edges)
            now = toc(obj.clock);
            for k = 1:numel(obj.rules.zones)
                z = obj.rules.zones{k};
                state = obj.zoneState(k);
                inside = z.enabled && y >= z.start_y && y <= z.end_y;
                crossed = z.enabled && ~state.inside && ~inside && strcmp(z.mode, 'passive') ...
                    && z.delay_s == 0 && min(previousY, y) < z.start_y && max(previousY, y) > z.end_y;
                if (inside || crossed) && ~state.inside
                    state.entered = now;
                    state.licks = 0;
                    state.attemptedVisit = false;
                    event = struct('zone', z.name);
                    if state.selected && isnan(state.draw)
                        state.draw = rand;
                        event.draw = state.draw;
                        event.probability = z.probability;
                        event.selected = state.draw < z.probability;
                    end
                    obj.emit('zone_enter', event);
                elseif state.inside && ~inside
                    obj.emit('zone_exit', struct('zone', z.name));
                end
                state.inside = inside;
                sinceEntry = now - state.entered;
                if strcmp(z.mode, 'lick')
                    inWindow = inside;
                    if z.lick_window_s > 0
                        inWindow = sinceEntry <= z.lick_window_s;
                    end
                    if z.enabled && inWindow
                        state.licks = state.licks + edges;
                    end
                    eligible = inWindow && state.licks >= z.licks_required;
                else
                    eligible = (inside || crossed) && sinceEntry >= z.delay_s;
                end
                if z.enabled && state.selected && eligible && ~state.attemptedVisit && ...
                        state.count < z.max_per_lap && now - state.last >= z.refractory_s
                    state.attemptedVisit = true;
                    state.count = state.count + 1;
                    state.last = now;
                    obj.triggerZone(z, state.draw < z.probability);
                end
                if crossed
                    obj.emit('zone_exit', struct('zone', z.name));
                end
                obj.zoneState(k) = state;
            end
        end

        function triggerZone(obj, z, selected)
            if strcmp(z.type, 'reward')
                delivered = false;
                reason = 'probability';
                if selected
                    [delivered, reason] = obj.startValve(z.pulse_s);
                end
                event = struct('zone', z.name, 'mode', z.mode, 'delivered', delivered, ...
                    'pulse_s', z.pulse_s, 'probability', z.probability);
                if ~delivered
                    event.reason = reason;
                end
                obj.emit('reward', event);
            elseif selected
                s = obj.rules.visual_stim;
                if s.enabled
                    obj.startVisual(s.pulse_s);
                end
                obj.emit('visual_stim', struct('zone', z.name, 'line', s.channel, 'pulse_s', s.pulse_s));
            end
        end

        function [delivered, reason] = startValve(obj, pulse)
            delivered = false;
            reason = '';
            v = obj.rules.valve;
            now = toc(obj.clock);
            obj.pulseTimes = obj.pulseTimes(now - obj.pulseTimes < 60);
            if ~isnumeric(pulse) || ~isscalar(pulse) || ~isreal(pulse) || ...
                    ~isfinite(pulse) || pulse <= 0 || pulse > v.max_pulse_s
                reason = 'invalid_pulse';
                return
            elseif numel(obj.pulseTimes) >= v.max_rewards_per_min
                reason = 'rate_limit';
                return
            elseif now < obj.valveUntil || (~isempty(obj.waterSession) && obj.waterSession.Running)
                reason = 'valve_busy';
                return
            end

            if obj.simulate
                fprintf('Simulated valve pulse %.6g s\n', pulse);
            else
                if isempty(obj.waterSession)
                    reason = 'daq_unavailable';
                    return
                end
                scans = floor(pulse * obj.waterSession.Rate);
                if scans < 1
                    reason = 'below_daq_resolution';
                    return
                end
                try
                    preload(obj.waterSession, [repmat(v.on_volts, scans, 1); 0]);
                    start(obj.waterSession);
                catch err
                    obj.lowerOutput(obj.waterSession, 0);
                    obj.emit('error', struct('message', err.message));
                    reason = 'daq_error';
                    return
                end
            end
            started = toc(obj.clock);
            obj.valveUntil = started + pulse;
            obj.pulseTimes(end+1) = started;
            obj.rewardStarted = true;
            delivered = true;
        end

        function startVisual(obj, pulse)
            if obj.simulate
                fprintf('Simulated visual TTL %.6g s\n', pulse);
                return
            end
            obj.stopVisual();
            obj.visualTimer = timer('StartDelay', pulse, 'TimerFcn', @(~, ~) obj.stopVisual());
            write(obj.visualSession, true);
            start(obj.visualTimer);
        end

        function stopVisual(obj)
            if ~isempty(obj.visualTimer)
                stop(obj.visualTimer);
                delete(obj.visualTimer);
                obj.visualTimer = [];
            end
            obj.lowerOutput(obj.visualSession, false);
        end

        function lowerOutputs(obj)
            obj.stopVisual();
            obj.lowerOutput(obj.waterSession, 0);
            obj.valveUntil = -inf;
        end

        function emit(obj, type, fields)
            if nargin < 3
                fields = struct;
            end
            fields.type = type;
            obj.frameEvents{end+1} = orderfields(fields, [{'type'}; setdiff(fieldnames(fields), {'type'}, 'stable')]);
        end

        function publish(obj, vr)
            now = toc(obj.clock);
            if ~obj.isAcquiring && isempty(obj.frameEvents) && ~obj.sampleRequested && now - obj.lastIdle < 1
                return
            end
            zone = '';
            if ~isempty(obj.zoneState)
                first = find([obj.zoneState.inside], 1);
                if ~isempty(first)
                    zone = obj.zoneState(first).name;
                end
            end
            elapsed = 0;
            if obj.frame > 0
                elapsed = now - obj.startedAt;
            end
            sample = struct('t', elapsed, 'utc', obj.utcNow(), 'frame', obj.frame, ...
                'x', vr.position(1), 'y', vr.position(2), 'theta', vr.position(4), ...
                'position', obj.distanceBase + vr.position(2) - obj.lapOrigin, ...
                'world', vr.exper.worlds{vr.currentWorld}.name, 'trial', obj.trial, ...
                'lap_position', vr.position(2), 'licking', double(obj.licking), ...
                'licks', obj.sampledLicks, 'lick_total', obj.lickTotal, ...
                'reward', double(obj.rewardStarted), 'zone', zone, 'events', {obj.frameEvents});

            if obj.isAcquiring
                obj.logSample(sample);
            else
                obj.lastIdle = now;
            end
            if obj.streaming && obj.server.Connected && (~obj.isAcquiring || ...
                    mod(obj.frame - 1, obj.rules.stream_every_n_frames) == 0 || ...
                    obj.sampleRequested || ~isempty(obj.frameEvents))
                try
                    obj.writeSample(sample);
                catch err
                    obj.streaming = false;
                    fprintf('LuminosRig stream paused: %s\n', err.message);
                end
            end
            obj.frameEvents = {};
            obj.rewardStarted = false;
            obj.sampleRequested = false;
        end

        function openLogs(obj, request, vr)
            folder = '';
            if isfield(request, 'folder') && ischar(request.folder) && isrow(request.folder)
                folder = request.folder;
            end
            try
                assert(~isempty(folder) && isfolder(folder), 'Acquisition folder unavailable.');
                obj.openLogFiles(fullfile(folder, 'virmen'));
            catch err
                obj.closeLogs();
                base = fullfile(pwd, 'virmenLogs', char(datetime('now', 'TimeZone', 'UTC', ...
                    'Format', 'yyyy-MM-dd')));
                obj.openLogFiles(obj.uniqueLogFolder(base));
                message = sprintf('Local log fallback: %s (%s)', obj.logFolder, err.message);
                fprintf('%s\n', message);
                obj.emit('error', struct('message', message));
            end
            metadata = obj.metadata;
            metadata.world = vr.exper.worlds{vr.currentWorld}.name;
            metadata.luminos_utc = [];
            if isfield(request, 'utc') && isnumeric(request.utc) && isscalar(request.utc) ...
                    && isreal(request.utc) && isfinite(request.utc)
                metadata.luminos_utc = request.utc;
            end
            metadata.virmen_utc = request.receivedUtc;
            metadata.daq_device = obj.rules.daq_device;
            metadata.lick = obj.rules.lick;
            metadata.valve = obj.rules.valve;
            obj.writeJson('session.json', metadata);
        end

        function writeSample(obj, sample)
            % MATLAB can report a stalled send as a warning instead of an exception.
            id = 'asyncio:OutputStream:timeoutInDrain';
            original = warning('error', id);
            restore = onCleanup(@() warning(original)); %#ok<NASGU>
            writeline(obj.server, obj.asciiJson(sample));
        end

        function openLogFiles(obj, folder)
            if isfile(fullfile(folder, 'session.json')) || isfile(fullfile(folder, 'samples.csv'))
                folder = obj.uniqueLogFolder(folder);
            end
            [ok, message] = mkdir(folder);
            assert(ok, '%s', message);
            obj.logFolder = folder;
            obj.samplesFile = obj.openFile('samples.csv', 'W');
            obj.eventsFile = obj.openFile('events.jsonl', 'W');
            fprintf(obj.samplesFile, ['t,utc,frame,x,y,theta,position,lap_position,trial,zone,' ...
                'licking,licks,lick_total,reward,encoder_count\n']);
            obj.lastFlush = toc(obj.clock);
        end

        function logSample(obj, sample)
            fprintf(obj.samplesFile, '%.9f,%.9f,%d,%.15g,%.15g,%.15g,%.15g,%.15g,%d,"%s",%d,%d,%d,%d,%.15g\n', ...
                sample.t, sample.utc, sample.frame, sample.x, sample.y, ...
                sample.theta, sample.position, sample.lap_position, sample.trial, ...
                strrep(sample.zone, '"', '""'), sample.licking, sample.licks, ...
                sample.lick_total, sample.reward, obj.latestEncoderReading);
            for k = 1:numel(sample.events)
                event = sample.events{k};
                event.t = sample.t;
                event.utc = sample.utc;
                event.frame = sample.frame;
                fprintf(obj.eventsFile, '%s\n', jsonencode(event));
            end
            now = toc(obj.clock);
            if now - obj.lastFlush >= 1
                obj.closeLogs();
                obj.samplesFile = obj.openFile('samples.csv', 'A');
                obj.eventsFile = obj.openFile('events.jsonl', 'A');
                obj.lastFlush = now;
            end
        end

        function saveConfig(obj, frame)
            if nargin < 2
                frame = obj.frame + 1;
            end
            if obj.isAcquiring
                obj.configHistory{end+1} = struct('frame', frame, 'rules', obj.rules);
                obj.writeJson('config.json', obj.configHistory);
            end
        end

        function writeJson(obj, name, value)
            file = obj.openFile(name, 'w');
            cleanup = onCleanup(@() fclose(file)); %#ok<NASGU>
            fprintf(file, '%s\n', jsonencode(value));
        end

        function file = openFile(obj, name, mode)
            [file, message] = fopen(fullfile(obj.logFolder, name), mode, 'n', 'UTF-8');
            assert(file >= 0, '%s', message);
        end

        function closeLogs(obj)
            if obj.samplesFile >= 0
                fclose(obj.samplesFile);
                obj.samplesFile = -1;
            end
            if obj.eventsFile >= 0
                fclose(obj.eventsFile);
                obj.eventsFile = -1;
            end
        end
    end

    methods (Static, Access = private)
        function folder = uniqueLogFolder(base)
            stamp = char(datetime('now', 'TimeZone', 'UTC', 'Format', 'HHmmss_SSS'));
            folder = fullfile(base, stamp);
            index = 0;
            while isfolder(folder)
                index = index + 1;
                folder = fullfile(base, sprintf('%s_%d', stamp, index));
            end
        end

        function utc = utcNow()
            utc = posixtime(datetime('now', 'TimeZone', 'UTC'));
        end

        function line = asciiJson(sample)
            % writeline accepts ASCII. JSON escapes preserve all UTF-8 text values.
            line = jsonencode(sample);
            for k = fliplr(find(line > 127))
                line = [line(1:k-1), sprintf('\\u%04x', double(line(k))), line(k+1:end)];
            end
        end

        function lowerOutput(output, value)
            if ~isempty(output)
                try
                    if output.Running
                        stop(output);
                    end
                    flush(output);
                    write(output, value);
                catch err
                    warning('LuminosRig:OutputShutdown', '%s', err.message);
                end
            end
        end
    end
end
