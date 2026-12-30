// Hardware.swift — what INFO says about the machine, where a program asks for it.

import Foundation

public enum AmigaHardware {
    /// True only when the agent says so: "fpu=no". An agent that does not
    /// name the FPU leaves the question open, and open is not "missing".
    public static func lacksFPU(_ info: [String: String]) -> Bool {
        info["fpu"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "no"
    }
}
