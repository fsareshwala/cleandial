# Clean Dial — Swift Coding Style Guide

This document defines the coding style conventions for the **Clean Dial** (`cleandial`) codebase.
All production code (`cleandial/`) and test code (`cleandialTests/`, `cleandialUITests/`)—both human
and AI-authored—must follow these rules.

---

## 1. Mandatory Control Flow & Readability Rules

These rules are strictly enforced across the entire codebase, including AI-assisted edits.

### 1.1 Explicit `return` for Boolean Returns

When returning a `Bool` from a function, method, or computed property, never rely on Swift's
implicit single-expression return. Always write the explicit `return` keyword.

**Do:**

```swift
func anyContactNeedsFormatting() -> Bool {
  return validContacts.contains { $0.needsFormatting(toFormat: selectedFormatType) }
}
```

**Don't:**

```swift
func anyContactNeedsFormatting() -> Bool {
  validContacts.contains { $0.needsFormatting(toFormat: selectedFormatType) }
}
```

### 1.2 Avoid `!` When Returning a Boolean

When returning a `Bool`, do not use the logical NOT (`!`) modifier or return an inverted expression
inline. Write an explicit multi-line `if` / `else` returning `true` and `false` (each on its own
line).

**Do:**

```swift
var hasValidPhoneNumber: Bool {
  if parsedPhoneNumber == PhoneNumber.notPhoneNumber() {
    return false
  } else {
    return true
  }
}

func needsFormatting(toFormat: PhoneNumberFormat) -> Bool {
  if formattedPhoneNumberIfNeeded(for: toFormat) == nil {
    return false
  } else {
    return true
  }
}
```

**Don't:**

```swift
var hasValidPhoneNumber: Bool {
  return parsedPhoneNumber != PhoneNumber.notPhoneNumber()
}

func isActive() -> Bool {
  return !isDisabled
}
```

### 1.3 Never Write Single-Line `if` or `guard` Statements

Control-flow statements (`if`, `else`, `guard`, `for`, `while`, `switch`) must never be written on
a single line. Always place the condition/header, body statements, and closing brace on separate
lines.

**Do:**

```swift
if isReady {
  proceed()
}

guard let label = devicePhoneNumber.label else {
  return ""
}
```

**Don't:**

```swift
if isReady { proceed() }

guard let label = devicePhoneNumber.label else { return "" }
```

### 1.4 Blank Line After Control Structure Closing Braces

Place a single blank line after the closing `}` of any control structure (`if`, `if`/`else`,
`guard`, `for`, `while`, `repeat`/`while`, `switch`, `do`/`catch`, `defer`, and `#if`/`#endif`) to
visually separate it from statements that follow in the same scope.

**Exceptions:**
- Do **not** add a blank line when the very next non-whitespace line is another closing `}`
  (closing nested blocks).
- Do **not** add a blank line before a continuation clause that belongs to the same control
  structure (`else`, `else if`, `catch`, `case`, `while` in `repeat`/`while`).

**Do:**

```swift
guard !isFetchingContacts else {
  return
}

isFetchingContacts = true
```

```swift
if delay > 0 {
  try? await Task.sleep(nanoseconds: delay)
}

for contact in contacts {
  continuation.yield(contact)
}

continuation.finish()
```

```swift
// No blank line needed before closing braces of enclosing scopes
for contact in batch {
  if contact.hasValidPhoneNumber {
    validContacts.append(contact)
  } else {
    invalidContacts.append(contact)
  }
}
```

**Don't:**

```swift
guard !isFetchingContacts else {
  return
}
isFetchingContacts = true
```

This rule also applies inside SwiftUI `@ViewBuilder` closures when an `if` or `switch` block is
followed by another sibling view.

### 1.5 Avoid the Ternary Operator (`? :`)

Do not use the ternary conditional operator (`condition ? trueValue : falseValue`). The `?` and `:`
punctuation reduces readability compared to explicit control flow. Use an explicit multi-line
`if` / `else` statement (or SwiftUI `if` / `else` view branch) instead.

> Note: Standard Swift optional syntax (`Type?`, optional chaining `?.`, nil-coalescing `??`,
> `as?`, `try?`) is **not** the ternary operator and remains idiomatic.

**Do:**

```swift
if phoneNumber == formatted {
  return nil
} else {
  return formatted
}
```

```swift
if isSelected {
  Image(systemName: "checkmark.circle.fill")
    .foregroundStyle(.blue)
} else {
  Image(systemName: "circle")
    .foregroundStyle(.gray)
}
```

**Don't:**

```swift
return phoneNumber == formatted ? nil : formatted

Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
  .foregroundStyle(isSelected ? .blue : .gray)
```

---

## 2. Formatting & Layout

- **Indentation:** 2 spaces (no tabs).
- **Braces:** K&R style—opening `{` on the same line separated by a single space. Wrap long
  parameter lists, multi-argument calls, and multi-line collections with 2-space indentation and
  closing delimiters aligned with the opening statement.
- **Line Length:** Aim to wrap lines around 100 characters for readability.
- **Semicolons:** Never use trailing semicolons.
- **Trailing Commas:** Use trailing commas in multi-line array and dictionary literals.
- **Blank Lines:** Use a single blank line to separate logical groups of statements, properties,
  methods, and `// MARK:` sections. Avoid consecutive blank lines.

---

## 3. Imports & File Organization

- **Imports:** Sort `import` statements alphabetically at the top of each file. In test files,
  place `@testable import cleandial` after framework imports, separated by a blank line.
- **Section Markers:** Use `// MARK: - Section Name` in longer files (e.g., test suites and test
  helpers) to separate logical sections.
- **Private Helpers & Previews:** Keep helper views/methods `private` and place `#Preview` blocks
  at the bottom of SwiftUI view files.
- **Static Namespaces:** Group stateless static utilities or constants inside caseless `enum` types
  (e.g., `Util`, `AppLinks`) so they cannot be instantiated.

---

## 4. Naming, Types & Safety

- **Casing:** `UpperCamelCase` for types, protocols, and actors; `lowerCamelCase` for properties,
  methods, parameters, local variables, and enum cases.
- **Value Types First:** Prefer `struct` and `enum` over `class`. Use `final class` where reference
  semantics are required (`@Observable` view models like `ContactListViewModel`, thread-safe test
  mocks) unless inheritance is required (e.g., `UIApplicationDelegate`, UIKit coordinators).
- **Boolean Naming:** Name boolean properties and predicates so they read naturally as assertions
  (e.g., `isChecked`, `hasValidPhoneNumber`, `isFetchingContacts`, `isFormattingInProgress`).
- **Immutability & Access Control:** Default to `let` for constants and `private` for internal
  helpers and subviews. Expose `internal` or `public` symbols only when shared across files or
  targets.
- **Optionals:** Avoid force unwrapping (`!`) in production code. Use `guard let`, `if let`, or
  nil-coalescing (`??`) with explicit fallbacks.

---

## 5. SwiftUI, Architecture & Concurrency

- **State Management:** Use `@State private var` for view-owned state, `@Binding var` for parent
  bindings, `@Environment(\...) private var` for environment values (`dismiss`, `openURL`,
  `scenePhase`), and `@Observable` (`Observation` framework) for view models. Avoid Combine
  (`ObservableObject`, `@Published`).
- **Concurrency:** Prefer structured Swift Concurrency (`async`/`await`, `Task`, `AsyncStream`) over
  completion handlers. Annotate UI-bound view models with `@MainActor` and mark services/models
  `Sendable` where appropriate (the project builds with `SWIFT_VERSION = 5.0` without default
  `MainActor` isolation).
- **Modern Modifiers:** Prefer `.foregroundStyle(...)` over `.foregroundColor(...)` and
  `.clipShape(.rect(cornerRadius: ...))` over `.cornerRadius(...)`.
- **Separation of Concerns:** Keep Contacts access behind `ContactStoreProviding`, analytics events
  strongly typed in `AnalyticsEvent` / `AnalyticsLogging`, external URLs in `AppLinks`, cross-app
  discovery via `ios-shared` (`OtherApps`), and shared UI primitives (`IconHeaderView`,
  `SelectionIndicatorView`, `MessageView`, `ActionView`, `Sheet`) reusable.

---

## 6. Comments & Documentation

- Use `///` doc comments for shared types, protocols, and non-trivial methods.
- Use `//` comments to document *why* something is done (Contacts framework key-descriptor
  requirements, re-entrancy guards, `PhoneNumberUtility` thread safety), not to narrate obvious
  code.

---

## 7. Testing Conventions

- **Unit Tests (`cleandialTests`):** Use **Swift Testing** (`import Testing`, `@Suite`, `@Test`,
  `#expect`, `#require`).
- **UI Tests (`cleandialUITests`):** Use **XCTest / XCUIAutomation** (`final class ...: XCTestCase`,
  `@MainActor` test methods).
- **Determinism:** Use explicit international country codes in test phone numbers (e.g.,
  `+14155550100`, `+442079460958`) so formatting assertions are locale-independent.
- **Style Parity:** Apply the same control-flow, whitespace, explicit boolean return, and
  no-ternary rules in test files as in production code.
