function rules = luminosRules(input, track, initialDevice)
% Normalize JSON objects and validate all fields used by the rig.
if nargin < 3
    initialDevice = 'Dev3';
end
rules.daq_device = field(input, 'daq_device', initialDevice);
if isstring(rules.daq_device) && isscalar(rules.daq_device) && ~ismissing(rules.daq_device)
    rules.daq_device = char(rules.daq_device);
end
assert(ischar(rules.daq_device) && isrow(rules.daq_device) && ...
    strcmp(rules.daq_device, regexp(rules.daq_device, '^[A-Za-z][A-Za-z0-9_]*$', 'match', 'once')), ...
    'daq_device must be an NI device name matching [A-Za-z][A-Za-z0-9_]*.');
rules.track = fields(struct('start_y', track(1), 'end_y', track(2), ...
    'teleport_to_y', track(1)), field(input, 'track', struct), 'track');
t = rules.track;
number(t.start_y, -inf, inf, 'track.start_y');
number(t.end_y, -inf, inf, 'track.end_y');
assert(t.start_y < t.end_y, 'track.start_y must be below track.end_y.');
number(t.teleport_to_y, t.start_y, t.end_y, 'track.teleport_to_y');
assert(t.teleport_to_y < t.end_y, 'track.teleport_to_y must be below track.end_y.');

v = fields(struct('device', rules.daq_device, 'channel', 'ao0', 'on_volts', 10, ...
    'max_pulse_s', 0.2, 'max_rewards_per_min', 30), field(input, 'valve', struct), 'valve');
channel(v.device, v.channel, '^ao[0-9]+$', 'valve');
number(v.on_volts, eps, 10, 'valve.on_volts');
number(v.max_pulse_s, eps, inf, 'valve.max_pulse_s');
integer(v.max_rewards_per_min, 0, 'valve.max_rewards_per_min');
rules.valve = v;

l = fields(struct('device', rules.daq_device, 'channel', '', 'kind', 'digital', ...
    'threshold_v', 2.5, 'hysteresis_v', 0.1, 'invert', false, ...
    'debounce_s', 0.02, 'counter', ''), field(input, 'lick', struct), 'lick');
choice(l.kind, {'digital', 'analog'}, 'lick.kind');
assert(ischar(l.channel) && ischar(l.counter), 'lick channel and counter must be strings.');
if ~isempty(l.channel)
    expression = '^port[0-9]+/line[0-9]+$';
    if strcmp(l.kind, 'analog')
        expression = '^ai[0-9]+$';
    end
    channel(l.device, l.channel, expression, 'lick');
end
if ~isempty(l.counter)
    channel(l.device, l.counter, '^ctr[0-9]+$', 'lick.counter');
    assert(strcmp(l.kind, 'digital') && ~isempty(l.channel), ...
        'A lick counter requires a digital lick channel.');
end
boolean(l.invert, 'lick.invert');
number(l.threshold_v, -inf, inf, 'lick.threshold_v');
number(l.hysteresis_v, eps, inf, 'lick.hysteresis_v');
number(l.debounce_s, 0, inf, 'lick.debounce_s');
rules.lick = l;

s = fields(struct('enabled', false, 'device', rules.daq_device, 'channel', '', ...
    'pulse_s', 0.01), field(input, 'visual_stim', struct), 'visual_stim');
boolean(s.enabled, 'visual_stim.enabled');
assert(ischar(s.channel), 'visual_stim.channel must be a string.');
if s.enabled || ~isempty(s.channel)
    channel(s.device, s.channel, '^port[0-9]+/line[0-9]+$', 'visual_stim');
    assert(~strcmp(s.channel, 'port1/line0'), 'port1/line0 is reserved for the shutter.');
    assert(~(strcmpi(s.device, l.device) && strcmp(s.channel, l.channel)), ...
        'Lick input and visual stimulus output must use different lines.');
end
number(s.pulse_s, eps, inf, 'visual_stim.pulse_s');
rules.visual_stim = s;

rules.stream_every_n_frames = field(input, 'stream_every_n_frames', 1);
integer(rules.stream_every_n_frames, 1, 'stream_every_n_frames');
zones = field(input, 'zones', {});
assert(isempty(zones) || isstruct(zones) || iscell(zones), 'zones must be an array of objects.');
if isstruct(zones)
    zones = num2cell(zones);
end
rules.zones = {};
names = {};
for k = 1:numel(zones)
    z = fields(struct('name', '', 'type', '', 'enabled', true, 'start_y', NaN, ...
        'end_y', NaN, 'mode', 'passive', 'delay_s', 0, 'lick_window_s', 0, ...
        'licks_required', 1, 'pulse_s', min(0.015, v.max_pulse_s), 'probability', 1, ...
        'max_per_lap', 1, 'refractory_s', 0, 'laps', struct('kind', 'all')), zones{k}, 'zone');
    assert(ischar(z.name) && isrow(z.name) && ~isempty(strtrim(z.name)) && ...
        isempty(regexp(z.name, '[\r\n]', 'once')), 'Each zone needs a single-line name.');
    assert(~ismember(z.name, names), 'Duplicate zone name: %s.', z.name);
    names{end+1} = z.name; %#ok<AGROW>
    choice(z.type, {'reward', 'visual_stim'}, 'zone.type');
    choice(z.mode, {'passive', 'lick'}, 'zone.mode');
    assert(~strcmp(z.mode, 'lick') || ~isempty(l.channel), ...
        'Lick-mode zone %s requires a lick channel.', z.name);
    number(z.start_y, t.start_y, t.end_y, 'zone.start_y');
    number(z.end_y, t.start_y, t.end_y, 'zone.end_y');
    assert(z.start_y < z.end_y, 'Invalid position bounds for zone %s.', z.name);
    boolean(z.enabled, 'zone.enabled');
    number(z.pulse_s, eps, v.max_pulse_s, 'zone.pulse_s');
    number(z.probability, 0, 1, 'zone.probability');
    number(z.delay_s, 0, inf, 'zone.delay_s');
    number(z.lick_window_s, 0, inf, 'zone.lick_window_s');
    integer(z.licks_required, 1, 'zone.licks_required');
    integer(z.max_per_lap, 1, 'zone.max_per_lap');
    number(z.refractory_s, 0, inf, 'zone.refractory_s');
    z.laps = validateLaps(z.laps);
    if strcmp(z.type, 'visual_stim') && ~isfield(zones{k}, 'pulse_s')
        z = rmfield(z, 'pulse_s');
    end
    rules.zones{end+1} = z;
end
end

function laps = validateLaps(laps)
kind = field(laps, 'kind', 'all');
choice(kind, {'all', 'every_n', 'fraction', 'list'}, 'laps.kind');
switch kind
    case 'every_n'
        n = field(laps, 'n', NaN);
        offset = field(laps, 'offset', 0);
        integer(n, 1, 'laps.n');
        integer(offset, 0, 'laps.offset');
        assert(offset < n, 'laps.offset must be below laps.n.');
        laps = struct('kind', kind, 'n', n, 'offset', offset);
    case 'fraction'
        p = field(laps, 'p', NaN);
        number(p, 0, 1, 'laps.p');
        laps = struct('kind', kind, 'p', p);
    case 'list'
        values = field(laps, 'laps', []);
        assert(isnumeric(values) && isreal(values) && (isvector(values) || isempty(values)) && ...
            all(isfinite(values) & values >= 1 & fix(values) == values), ...
            'laps.laps must contain positive integers.');
        laps = struct('kind', kind, 'laps', {num2cell(values(:)')});
    otherwise
        laps = struct('kind', kind);
end
end

function result = fields(result, input, label)
assert(isstruct(input) && isscalar(input), '%s must be an object.', label);
for name = fieldnames(result)'
    result.(name{1}) = field(input, name{1}, result.(name{1}));
end
end

function value = field(input, name, fallback)
assert(isstruct(input) && isscalar(input), 'Expected a JSON object for %s.', name);
value = fallback;
if isfield(input, name)
    value = input.(name);
end
end

function number(value, lower, upper, label)
assert(isnumeric(value) && isreal(value) && isscalar(value) && isfinite(value) && ...
    value >= lower && value <= upper, 'Invalid value for %s.', label);
end

function integer(value, lower, label)
number(value, lower, inf, label);
assert(fix(value) == value, '%s must be an integer.', label);
end

function boolean(value, label)
assert(islogical(value) && isscalar(value), '%s must be true or false.', label);
end

function choice(value, choices, label)
assert(ischar(value) && ismember(value, choices), 'Invalid value for %s.', label);
end

function channel(device, value, expression, label)
assert(ischar(device) && isrow(device) && ~isempty(strtrim(device)), ...
    'A DAQ device name is required for %s.', label);
assert(ischar(value) && ~isempty(regexp(value, expression, 'once')), ...
    'Invalid DAQ channel for %s.', label);
end
