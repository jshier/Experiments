public import Disk

public extension DestinationOptions {
    /// These options without the kernel's own check that paths stay beneath the destination (`O_RESOLVE_BENEATH`): for the benchmark that
    /// measures what the check costs. ``EntryPath``'s checks and `O_NOFOLLOW_ANY` stay.
    func withoutKernelContainment() -> DestinationOptions {
        var options = self
        options.resolvesBeneath = false
        return options
    }
}
