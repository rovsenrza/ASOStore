import SwiftUI

extension EnvironmentValues {
    /// The clones service of this launch; nil means the app has no clones feature (Release until the
    /// backend ships, DEBUG without `-clonesMock`). Injected in `StorefrontApp` once the live
    /// service exists; until then the default decides.
    @Entry var cloneService: (any CloneService)? = CloneFeature.defaultService()
}
