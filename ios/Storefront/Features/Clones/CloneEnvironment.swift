import SwiftUI

extension EnvironmentValues {
    /// The clones service of this launch, injected in `StorefrontApp` (`CloneFeature.service(api:)`).
    /// nil (previews, views outside the app): no clones section.
    @Entry var cloneService: (any CloneService)?
}
