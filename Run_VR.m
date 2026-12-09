addpath(genpath(pwd));
worldFile = fullfile(pwd, 'experiments', 'LinearTrack_BH_20230417.mat');   % your world
data = load(worldFile, 'exper');
exper = data.exper;
exper.experimentCode = @luminosTask;
exper.userdata = struct('worldMatPath', worldFile, 'simulate', true);
exper.run();