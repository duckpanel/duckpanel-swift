import Foundation

func validationError(name: String, props: [String: Any], errorCapture: Bool) -> String? {
  guard (1...255).contains(name.unicodeScalars.count) else {
    return "event name must contain 1 to 255 characters"
  }
  guard name != "$error" || errorCapture else { return "$error is reserved for error capture" }
  if errorCapture && name == "$error" { return nil }
  guard props.count <= 255 else { return "more than 255 properties" }
  for value in props.values {
    guard validDepth(value, remaining: 3) else { return "property value exceeds depth 3" }
    guard JSONSerialization.isValidJSONObject([value]),
      let data = try? JSONSerialization.data(
        withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
    else { return "properties cannot be encoded as JSON" }
    guard data.count <= 8192 else { return "property value exceeds 8192 bytes" }
  }
  return nil
}

private func validDepth(_ value: Any, remaining: Int) -> Bool {
  if let object = value as? [String: Any] {
    return remaining > 0 && object.values.allSatisfy { validDepth($0, remaining: remaining - 1) }
  }
  if let array = value as? [Any] {
    return remaining > 0 && array.allSatisfy { validDepth($0, remaining: remaining - 1) }
  }
  return true
}

func validGroupType(_ type: String) -> Bool {
  (1...40).contains(type.utf8.count)
    && type.utf8.allSatisfy {
      (97...122).contains($0) || (48...57).contains($0) || $0 == 95
    }
}

func validGroups(_ groups: [String: String]) -> Bool {
  groups.count <= 5
    && groups.allSatisfy { type, id in
      validGroupType(type) && (1...255).contains(id.unicodeScalars.count)
    }
}
