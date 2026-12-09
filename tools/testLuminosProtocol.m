function testLuminosProtocol(headless)
% Run as a Luminos client, or pump ViRMEn task frames in-process with true TCP.
if nargin == 0
    headless = false;
end
root = fileparts(fileparts(mfilename('fullpath')));
addpath(genpath(root));
folder = tempname;
mkdir(folder);
rules = testRules();

if headless
    rig = LuminosRig(true);
    cleanup = onCleanup(@() delete(rig));
    code = luminosTask;
    source = struct('name', 'Protocol test track');
    primitives = struct('surface', struct('vertices', [0 0; -15 110; 0 0]), ...
        'startLocation', [0 -15 0 0]);
    experiment = struct('worlds', {{source}}, 'experimentCode', @luminosTask, ...
        'variables', struct('distancePerTurn', '100'), ...
        'userdata', struct('daqDevice', "StartupDAQ"));
    vr = struct('rig', rig, 'exper', experiment, 'position', primitives.startLocation, ...
        'worlds', {{primitives}}, 'currentWorld', 1, 'dp', zeros(1,4), ...
        'keyPressed', NaN, 'keyReleased', NaN, 'trialNumber', 0);
    vr = code.initialization(vr);
end

client = tcpclient('localhost', 5001, 'Timeout', 0.25);
configureTerminator(client, 'LF');
receivedEvents = {};
samples = {};
logFolder = fullfile(folder, 'virmen');
utc = posixtime(datetime('now', 'TimeZone', 'UTC'));

send(struct('cmd', 'config', 'rules', rules));
expect('config_applied');
send(struct('cmd', 'start', 'folder', folder, 'utc', utc));
writeline(client, 'start');
expect('session_start');
assert(isfile(fullfile(logFolder, 'session.json')));
session = jsondecode(fileread(fullfile(logFolder, 'session.json')));
assert(session.luminos_utc == utc);
if headless
    assert(strcmp(session.daq_device, 'StartupDAQ'));
end

nextRules = rules;
nextRules.daq_device = 'ProtocolDAQ_2';
nextRules.lick.device = 'LickDAQ';
send(struct('cmd', 'config', 'rules', nextRules));
rejection = expect('config_rejected');
assert(strcmp(rejection.reason, 'The VR DAQ cannot change during a recording.'));
if headless
    assert(rig.isAcquiring && strcmp(rig.rules.daq_device, session.daq_device));
end

bad = rules;
bad.zones{1}.end_y = 200;
send(struct('cmd', 'config', 'rules', bad));
rejection = expect('config_rejected');
assert(~isempty(rejection.reason));
writeline(client, 'unknown test line');
if headless
    tick(0, NaN);
    assert(rig.isAcquiring);
end

if headless
    previousRandom = rng(33);
    randomCleanup = onCleanup(@() rng(previousRandom)); %#ok<NASGU>
    seen = false(1, 2);
    for lap = 1:8
        tick(10, NaN);
        event = expect('reward', 'passive');
        assert(event.delivered);
        tick(12, NaN);
        tick(16, NaN);
        tick(10, NaN);
        assert(~hasEvent('reward', 'passive'));
        tick(30, NaN);
        assert(~hasEvent('reward', 'lick'));
        tick(31, 76);
        event = expect('reward', 'lick');
        assert(event.delivered);
        vr.keyReleased = 76;
        tick(40, NaN);
        tick(50, NaN);
        event = expect('reward', 'catch');
        seen(1 + double(event.delivered)) = true;
        tick(70, NaN);
        expect('visual_stim', 'screen');
        tick(110, NaN);
        expect('teleport');
        assert(vr.trialNumber == lap + 1 && vr.position(2) == -15);
    end
    assert(all(seen), 'The catch zone needs both probability outcomes.');
    tick(10, NaN);
    expect('reward', 'passive');
else
    fprintf('Use the arrow keys in the ViRMEn window. A passive reward is due at y=10.\n');
    expect('reward', 'passive', 60);
    fprintf('Enter y=30 to 35 and press L for the lick reward.\n');
    expect('reward', 'lick', 60);
    fprintf('Cross y=50 on successive laps until the catch zone shows both outcomes.\n');
    seen = false(1, 2);
    while ~all(seen)
        event = expect('reward', 'catch', 120);
        seen(1 + double(event.delivered)) = true;
    end
end

pause(0.02);
send(struct('cmd', 'reward', 'pulse_s', 0.015));
expect('reward_manual');
assert(~hasEvent('session_stop', ''));

% Defer a configuration change and verify the rolling limit includes all previous rewards.
rules.valve.max_rewards_per_min = 1;
send(struct('cmd', 'config', 'rules', rules));
if headless
    position = vr.position(2);
    tick(position, NaN);
    assert(rig.rules.valve.max_rewards_per_min == 100);
    tick(110, NaN);
else
    fprintf('Cross y=110 to apply the new rate limit.\n');
end
expect('config_applied', '', 60);
receivedEvents = receivedEvents(~cellfun(@(item) strcmp(item.type, 'reward'), receivedEvents));
send(struct('cmd', 'reward', 'pulse_s', 0.015));
refusal = expect('reward');
assert(~refusal.delivered && strcmp(refusal.reason, 'rate_limit'));

send(struct('cmd', 'stop', 'utc', utc + 1));
writeline(client, 'stop');
expect('session_stop');
if headless
    tick(vr.position(2), NaN);
    assert(~rig.isAcquiring);
end
assert(~hasEvent('session_stop', ''), 'Stop was acknowledged twice.');
assert(~any(ismember(string(arrayfun(@fopen, fileIds(), 'UniformOutput', false)), ...
    string({fullfile(logFolder, 'samples.csv'), fullfile(logFolder, 'events.jsonl')}))));
log = readtable(fullfile(logFolder, 'samples.csv'), 'TextType', 'string');
assert(isequal(log.frame, (1:height(log))'));
localEvents = readlines(fullfile(logFolder, 'events.jsonl'));
assert(any(contains(localEvents, '"type":"session_start"')) && ...
    any(contains(localEvents, '"type":"session_stop"')));
configs = jsondecode(fileread(fullfile(logFolder, 'config.json')));
assert(numel(configs) == 2);

badDevice = nextRules;
badDevice.daq_device = '2 invalid';
send(struct('cmd', 'config', 'rules', badDevice));
rejection = expect('config_rejected');
assert(contains(rejection.reason, 'daq_device'));
if headless
    assert(strcmp(rig.rules.daq_device, session.daq_device));
    rig.latestEncoderReading = 125;
end
send(struct('cmd', 'config', 'rules', nextRules));
expect('config_applied');
if headless
    assert(strcmp(rig.rules.daq_device, nextRules.daq_device));
    assert(strcmp(rig.rules.valve.device, nextRules.daq_device));
    assert(strcmp(rig.rules.visual_stim.device, nextRules.daq_device));
    assert(strcmp(rig.rules.lick.device, nextRules.lick.device));
    assert(rig.latestEncoderReading == 0);
    rig.recordMovementScan(900);
    assert(rig.latestEncoderReading == 900);
    rig.recordMovementScan(901);
    assert(rig.latestEncoderReading == 900);
end

reservedCounter = nextRules;
reservedCounter.lick.device = nextRules.daq_device;
reservedCounter.lick.counter = 'ctr0';
send(struct('cmd', 'config', 'rules', reservedCounter));
rejection = expect('config_rejected');
assert(contains(rejection.reason, 'ctr0 is reserved'));

if headless
    for k = 1:numel(samples)
        sample = samples{k};
        index = find(log.frame == sample.frame, 1);
        if ~isempty(index) && abs(log.utc(index) - sample.utc) < 1e-5
            assert(log.reward(index) == sample.reward && log.y(index) == sample.y);
        end
    end
    assert(sum(contains(localEvents, '"type":"session_start"')) == 1);
    assert(sum(contains(localEvents, '"type":"session_stop"')) == 1);
    clear client
    pause(0.08);
    client = tcpclient('localhost', 5001, 'Timeout', 0.25);
    configureTerminator(client, 'LF');
    folderTwo = fullfile(folder, 'next');
    mkdir(folderTwo);
    send(struct('cmd', 'start', 'folder', folderTwo, 'utc', utc + 2));
    expect('session_start');
    nextSession = jsondecode(fileread(fullfile(folderTwo, 'virmen', 'session.json')));
    assert(strcmp(nextSession.daq_device, nextRules.daq_device));
    send(struct('cmd', 'stop'));
    expect('session_stop');
    clear client cleanup
    checkLegacy(folder);
end
fprintf('Protocol checks passed. Logs are in %s\n', folder);

    function send(message)
        writeline(client, jsonencode(message));
    end

    function tick(y, key)
        pause(0.02);
        vr.dp = [0 y - vr.position(2) 0 0];
        vr.keyPressed = key;
        vr = code.runtime(vr);
        vr.keyReleased = NaN;
        drain();
    end

    function found = hasEvent(type, zone)
        found = any(cellfun(@(event) matchesEvent(event, type, zone), receivedEvents));
    end

    function match = matchesEvent(event, type, zone)
        match = strcmp(event.type, type) && (isempty(zone) || ...
            (isfield(event, 'zone') && strcmp(event.zone, zone)));
    end

    function event = expect(type, zone, timeout)
        if nargin < 2
            zone = '';
        end
        if nargin < 3
            timeout = 5;
        end
        deadline = tic;
        while toc(deadline) < timeout
            index = find(cellfun(@(item) matchesEvent(item, type, zone), receivedEvents), 1);
            if ~isempty(index)
                event = receivedEvents{index};
                receivedEvents(index) = [];
                return
            end
            if headless
                tick(vr.position(2), NaN);
            else
                pause(0.02);
                drain();
            end
        end
        error('Timed out waiting for %s %s.', type, zone);
    end

    function drain()
        while client.NumBytesAvailable > 0
            line = readline(client);
            fprintf('%s\n', line);
            if ~startsWith(line, '{')
                continue
            end
            sample = jsondecode(line);
            assert(all(isfield(sample, {'t','utc','frame','x','y','theta','position','world', ...
                'trial','lap_position','licking','licks','lick_total','reward','zone','events'})));
            assert(isfinite(sample.utc) && sample.t >= 0 && sample.frame >= 0);
            samples{end+1} = sample;
            if isstruct(sample.events)
                sample.events = num2cell(sample.events);
            end
            receivedEvents = [receivedEvents, reshape(sample.events, 1, [])];
        end
    end
end

function rules = testRules()
rules.track = struct('start_y', -15, 'end_y', 110, 'teleport_to_y', -15);
rules.lick = struct('channel', 'port1/line3', 'debounce_s', 0);
rules.valve = struct('max_rewards_per_min', 100);
rules.zones = {zone('passive', 10), zone('lick', 30), zone('catch', 50), zone('screen', 70)};
rules.zones{2}.mode = 'lick';
rules.zones{3}.probability = 0.5;
rules.zones{4}.type = 'visual_stim';
end

function value = zone(name, y)
value = struct('name', name, 'type', 'reward', 'start_y', y, 'end_y', y + 5, ...
    'pulse_s', 0.002);
end

function checkLegacy(folder)
rig = Rig();
cleanup = onCleanup(@() delete(rig)); %#ok<NASGU>
client = tcpclient('localhost', 5001, 'Timeout', 0.25);
writeline(client, 'start');
waitForAcquiring(rig, true);
writeline(client, '{"cmd":"config"}');
pause(0.05);
assert(rig.isAcquiring);
writeline(client, 'stop');
waitForAcquiring(rig, false);

file = fullfile(folder, 'legacy.data');
vr = struct('rig', rig, 'position', [0 0 0 0], 'trialNumber', 0, ...
    'worlds', {{struct('startLocation', [0 0 0 0])}}, 'currentWorld', 1, ...
    'dp', zeros(1,4), 'textClicked', NaN, 'fid', fopen(file, 'w'));
code = genericExperiment_BH;
vr = code.runtime(vr);
assert(vr.position(2) == -15 && vr.trialNumber == 0);
code.termination(vr);
assert(~ismember(vr.fid, fileIds()));
assert(dir(file).bytes == 8 * 8);
end

function waitForAcquiring(rig, expected)
deadline = tic;
while rig.isAcquiring ~= expected && toc(deadline) < 3
    pause(0.02);
end
assert(rig.isAcquiring == expected);
end

function ids = fileIds()
if exist('openedFiles', 'builtin') || exist('openedFiles', 'file')
    ids = openedFiles;
else
    ids = fopen('all');
end
end
