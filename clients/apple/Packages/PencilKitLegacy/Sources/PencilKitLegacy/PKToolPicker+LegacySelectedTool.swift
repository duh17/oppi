import PencilKit

// PencilKit deprecated `PKToolPicker.selectedTool` in iOS 18 in favor of `selectedToolItem`, but
// the item API cannot do what it does: setting `selectedToolItem` "will select the tool with the
// matching identifier without altering the item", and `PKToolPickerInkingItem` has no color or
// width setter. So only `selectedTool` can put the last pen's color and width into a live picker,
// which the markup canvas does when it opens (PaperMarkupCanvasHostController). The deprecated
// calls live here, in a target that does not treat warnings as errors, and nowhere else.
extension PKToolPicker {
    public var legacySelectedTool: any PKTool {
        get { selectedTool }
        set { selectedTool = newValue }
    }
}
