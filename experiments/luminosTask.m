function code = luminosTask
% Generic ViRMEn task driven by the rules sent from Luminos.
code.initialization = @initializeTask;
code.runtime = @runFrame;
code.termination = @finishTask;
end

function vr = initializeTask(vr)
vr.rig.initializeTask(vr);
device = 'Dev3';
options = vr.exper.userdata;
if isstruct(options) && isfield(options, 'daqDevice')
    device = options.daqDevice;
end
vr.rig.initializeDaq(device);
end

function vr = runFrame(vr)
vr = vr.rig.step(vr);
end

function vr = finishTask(vr)
vr.rig.finish(vr);
end
