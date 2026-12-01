class ProbeState {
    init {
        this.value = "root initialized";
    }
}

local probe = new ProbeState();
function OnRootInitialized {
    return probe.value;
}
