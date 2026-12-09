function exportWorldGeometry(matFile, outFile, units)
% Export ordered worlds from a saved ViRMEn experiment.
if nargin < 3
    units = 'world_units';
end
root = fileparts(fileparts(mfilename('fullpath')));
addpath(genpath(fullfile(root, 'bin')));
addpath(fullfile(root, 'experiments'), fullfile(root, 'movements'), fullfile(root, 'transformations'));
addpath(genpath(fullfile(root, 'shapes')));
data = load(matFile, 'exper');
assert(isfield(data, 'exper') && isa(data.exper, 'virmenExperiment'), ...
    'The MAT file must contain a ViRMEn experiment named exper.');

worlds = cell(1, numel(data.exper.worlds));
for k = 1:numel(worlds)
    source = data.exper.worlds{k};
    world = loadVirmenWorld(source);
    vertices = world.surface.vertices';
    y = [vertices(:, 2); world.startLocation(2)];
    worlds{k} = struct('name', source.name, ...
        'walls', {matrixRows(world.walls.endpoints)}, ...
        'floor_outline', {floorOutline(vertices, double(world.surface.triangulation') + 1)}, ...
        'start_location', world.startLocation, ...
        'track', struct('start_y', min(y), 'end_y', max(y)), 'units', units);
end

[file, message] = fopen(outFile, 'w', 'n', 'UTF-8');
assert(file >= 0, '%s', message);
cleanup = onCleanup(@() fclose(file)); %#ok<NASGU>
fprintf(file, '%s\n', jsonencode(struct('units', units, 'worlds', {worlds})));
end

function segments = floorOutline(vertices, triangles)
% Keep the boundary edges of the lowest horizontal surface, welding coincident vertices.
segments = {};
if isempty(triangles)
    return
end
z = reshape(vertices(triangles(:), 3), size(triangles));
level = max(z, [], 2) - min(z, [], 2) <= 1e-8;
if ~any(level)
    return
end
floorZ = min(z(level, 1));
triangles = triangles(level & abs(z(:, 1) - floorZ) <= 1e-8, :);
[xy, ~, index] = unique(vertices(:, 1:2), 'rows');
faces = reshape(index(triangles), size(triangles));
area2 = (xy(faces(:,2),1) - xy(faces(:,1),1)) .* (xy(faces(:,3),2) - xy(faces(:,1),2)) - ...
    (xy(faces(:,2),2) - xy(faces(:,1),2)) .* (xy(faces(:,3),1) - xy(faces(:,1),1));
faces = unique(sort(faces(abs(area2) > 1e-12, :), 2), 'rows');
edges = [faces(:, [1 2]); faces(:, [1 3]); faces(:, [2 3])];
[edge, ~, group] = unique(edges, 'rows');
boundary = edge(accumarray(group, 1) == 1, :);
segments = matrixRows([xy(boundary(:,1), :), xy(boundary(:,2), :)]);
end

function rows = matrixRows(values)
rows = num2cell(values, 2)';
end
