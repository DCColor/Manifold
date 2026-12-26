//
//  ScopeHeaderText.swift
//  ColorimetryModel
//
//  What a scope's header says after its name. With no source there is no picture to describe: the matrix and ruler would be
//  the assumed Rec. 709, which reads as a fact about a picture that isn't there.
//

public enum ScopeHeaderText {
    /// The words for a window with nothing connected or open, on every scope.
    public static let noSource = "no source"

    /// `described`: the header's own suffix, " · luma Rec. 709 (10-bit)". Replaced whole when there is no source.
    public static func suffix(sourcePresent: Bool, described: @autoclosure () -> String) -> String {
        sourcePresent ? described() : " · \(noSource)"
    }
}
