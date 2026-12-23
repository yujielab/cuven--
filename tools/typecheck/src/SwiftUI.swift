@_exported import Foundation
@_exported import UIKit
@_exported import Observation

public typealias CGFloat = Foundation.CGFloat

@MainActor @preconcurrency public protocol View { associatedtype Body: View; @ViewBuilder @MainActor @preconcurrency var body: Body { get } }
extension Never: View { public var body: Never { fatalError() } }
public protocol Prim: View where Body == Never {}
extension Prim { public var body: Never { fatalError() } }
public struct EmptyView: Prim { public nonisolated init() {} }
public struct TupleView<T>: Prim {}
public struct Cond<A: View, B: View>: Prim {}
extension Optional: View where Wrapped: View { public var body: Never { fatalError() } }
@resultBuilder public struct ViewBuilder {
    public static func buildExpression<C: View>(_ c: C) -> C { c }
    public static func buildBlock() -> EmptyView { EmptyView() }
    public static func buildBlock<C: View>(_ c: C) -> C { c }
    public static func buildBlock<each C: View>(_ c: repeat each C) -> TupleView<(repeat each C)> { TupleView() }
    public static func buildIf<C: View>(_ c: C?) -> C? { c }
    public static func buildEither<A: View, B: View>(first: A) -> Cond<A, B> { Cond() }
    public static func buildEither<A: View, B: View>(second: B) -> Cond<A, B> { Cond() }
    public static func buildLimitedAvailability<C: View>(_ c: C) -> AnyView { AnyView(c) }
}
public struct AnyView: Prim { public init<V: View>(_ v: V) {} }
public struct Mod<C, M>: Prim {}
@MainActor @preconcurrency public protocol ViewModifier { associatedtype Body: View; @ViewBuilder @MainActor @preconcurrency func body(content: Content) -> Body; typealias Content = ModContent<Self> }
public struct ModContent<M>: Prim {}
extension View { public nonisolated func modifier<M>(_ m: M) -> Mod<Self, M> { Mod() } }

public protocol DynamicProperty {}
@propertyWrapper public struct State<V>: DynamicProperty { public init(wrappedValue: V) {}; public init(initialValue: V) {}
    public init() where V: ExpressibleByNilLiteral {}
    public var wrappedValue: V { get { fatalError() } nonmutating set {} }; public var projectedValue: Binding<V> { fatalError() } }
@propertyWrapper @dynamicMemberLookup public struct Binding<V>: DynamicProperty {
    @preconcurrency public init(get: @escaping @isolated(any) @Sendable () -> V, set: @escaping @isolated(any) @Sendable (V) -> Void) {}
    public init(projectedValue: Binding<V>) {}
    public static func constant(_ v: V) -> Binding<V> { fatalError() }
    public var wrappedValue: V { get { fatalError() } nonmutating set {} }; public var projectedValue: Binding<V> { self }
    public subscript<S>(dynamicMember k: WritableKeyPath<V, S>) -> Binding<S> { fatalError() } }
@propertyWrapper public struct Bindable<V: AnyObject> { public init(wrappedValue: V) {}; public init(_ v: V) {}; public var wrappedValue: V { fatalError() }; public var projectedValue: Bindable<V> { self } }
@propertyWrapper public struct Environment<V>: DynamicProperty {
    public init(_ k: KeyPath<EnvironmentValues, V>) {}
    public init(_ t: V.Type) where V: AnyObject, V: Observable {}
    public init<T>(_ t: T.Type) where V == T?, T: AnyObject, T: Observable {}
    public var wrappedValue: V { fatalError() } }
public struct EnvironmentValues { public var locale = Locale.current, dynamicTypeSize = DynamicTypeSize.large, accessibilityReduceMotion = false, accessibilityReduceTransparency = false, colorScheme = ColorScheme.dark
    public var horizontalSizeClass: UserInterfaceSizeClass?, displayScale = CGFloat(2), scenePhase = ScenePhase.active, openURL = 0, dismiss = DismissAction() }
public struct DismissAction { public func callAsFunction() {} }
public enum ScenePhase { case active, inactive, background }
public enum UserInterfaceSizeClass { case compact, regular }
public enum ColorScheme { case light, dark }
public enum DynamicTypeSize: Comparable { case small, medium, large, xLarge, xxLarge, xxxLarge, accessibility1; public var isAccessibilitySize: Bool { false } }

public struct Text: Prim, Equatable { public init<S: StringProtocol>(_ s: S) {}; public init(verbatim: String) {}
    public func font(_ f: Font?) -> Text { self }; public func bold() -> Text { self }; public func monospacedDigit() -> Text { self }; public func fontWeight(_ w: Font.Weight?) -> Text { self }
    public static func + (a: Text, b: Text) -> Text { a } }
public struct Image: Prim { public init(systemName: String) {}; public init(_ n: String) {}; public func resizable() -> Image { self }; public enum Scale { case small, medium, large } }
public enum ButtonRole: Equatable { case cancel, destructive, close, confirm }
public struct Label<T: View, I: View>: Prim { public init(@ViewBuilder title: () -> T, @ViewBuilder icon: () -> I) {} }
extension Label where T == Text, I == Image { public init<S: StringProtocol>(_ s: S, systemImage: String) {} }
public struct Button<L: View>: Prim {
    @preconcurrency public init(action: @escaping @MainActor () -> Void, @ViewBuilder label: () -> L) {}
    @preconcurrency public init(role: ButtonRole?, action: @escaping @MainActor () -> Void, @ViewBuilder label: () -> L) {} }
extension Button where L == Text {
    @preconcurrency public init<S: StringProtocol>(_ s: S, action: @escaping @MainActor () -> Void) {}
    @preconcurrency public init<S: StringProtocol>(_ s: S, role: ButtonRole?, action: @escaping @MainActor () -> Void) {} }
extension Button where L == Label<Text, Image> {
    @preconcurrency public init<S: StringProtocol>(_ s: S, systemImage: String, action: @escaping @MainActor () -> Void) {}
    @preconcurrency public init<S: StringProtocol>(_ s: S, systemImage: String, role: ButtonRole?, action: @escaping @MainActor () -> Void) {} }
public struct Menu<L: View, C: View>: Prim { public init(@ViewBuilder content: () -> C, @ViewBuilder label: () -> L) {} }
extension Menu where L == Text { public init<S: StringProtocol>(_ s: S, @ViewBuilder content: () -> C) {} }
extension Menu where L == Label<Text, Image> { public init<S: StringProtocol>(_ s: S, systemImage: String, @ViewBuilder content: () -> C) {} }
public struct Section<H: View, C: View, F: View>: Prim {}
extension Section where H == Text, F == EmptyView { public init<S: StringProtocol>(_ s: S, @ViewBuilder content: () -> C) {} }
extension Section where H == EmptyView, F == EmptyView { public init(@ViewBuilder content: () -> C) {} }
public struct ForEach<D: RandomAccessCollection, ID: Hashable, C>: Prim {}
extension ForEach where ID == D.Element.ID, C: View, D.Element: Identifiable { public init(_ d: D, @ViewBuilder content: @escaping (D.Element) -> C) {} }
extension ForEach where C: View { public init(_ d: D, id: KeyPath<D.Element, ID>, @ViewBuilder content: @escaping (D.Element) -> C) {} }
extension ForEach where D == Range<Int>, ID == Int, C: View { public init(_ d: Range<Int>, @ViewBuilder content: @escaping (Int) -> C) {} }
public struct Group<C: View>: Prim { public init(@ViewBuilder content: () -> C) {} }
public struct HStack<C: View>: Prim { public init(alignment: VerticalAlignment = .center, spacing: CGFloat? = nil, @ViewBuilder content: () -> C) {} }
public struct VStack<C: View>: Prim { public init(alignment: HorizontalAlignment = .center, spacing: CGFloat? = nil, @ViewBuilder content: () -> C) {} }
public struct ZStack<C: View>: Prim { public init(alignment: Alignment = .center, @ViewBuilder content: () -> C) {} }
public struct Spacer: Prim { public init(minLength: CGFloat? = nil) {} }
public struct ProgressView: Prim { public init() {} }
public struct Divider: Prim { public init() {} }
public struct HorizontalAlignment { public static let leading = Self(), center = Self(), trailing = Self() }
public struct VerticalAlignment { public static let top = Self(), center = Self(), bottom = Self(), firstTextBaseline = Self(), lastTextBaseline = Self() }
public struct Alignment { public static let center = Self(), leading = Self(), trailing = Self(), top = Self(), bottom = Self(), topLeading = Self(), topTrailing = Self(), bottomLeading = Self(), bottomTrailing = Self() }
public enum TextAlignment { case leading, center, trailing }
public struct Edge { public struct Set: OptionSet, Sendable { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }
    public static let top = Set(rawValue: 1), leading = Set(rawValue: 2), bottom = Set(rawValue: 4), trailing = Set(rawValue: 8), horizontal = Set(rawValue: 10), vertical = Set(rawValue: 5), all = Set(rawValue: 15) } }
public protocol Layout { }
public struct AnyLayout: Layout { public init<L: Layout>(_ l: L) {}; @MainActor public func callAsFunction<V: View>(@ViewBuilder _ c: () -> V) -> some View { Group(content: c) } }
public struct HStackLayout: Layout { public init(alignment: VerticalAlignment = .center, spacing: CGFloat? = nil) {} }
public struct VStackLayout: Layout { public init(alignment: HorizontalAlignment = .center, spacing: CGFloat? = nil) {} }

public protocol ShapeStyle: Sendable {}
public struct Color: ShapeStyle, View, Hashable { public init(white: Double, opacity: Double = 1) {}; public init(red: Double, green: Double, blue: Double, opacity: Double = 1) {}; public var body: Never { fatalError() }
    public static let primary = Color(white: 0), secondary = Color(white: 0), white = Color(white: 0), black = Color(white: 0), clear = Color(white: 0), accentColor = Color(white: 0), red = Color(white: 0)
    public func opacity(_ o: Double) -> Color { self } }
extension ShapeStyle where Self == Color { public static var white: Color { .white }; public static var black: Color { .black }; public static var primary: Color { .primary }; public static var secondary: Color { .secondary }; public static var red: Color { .red }; public static var clear: Color { .clear } }
public struct StrokeStyle { public init(lineWidth: CGFloat = 1, lineCap: CGLineCap = .butt) {} }
public enum CGLineCap { case butt, round, square }
public protocol Shape: View {}
extension Shape { public var body: Never { fatalError() }
    public func stroke<S: ShapeStyle>(_ s: S, lineWidth: CGFloat = 1) -> some Shape { Circle() }
    public func stroke<S: ShapeStyle>(_ s: S, style: StrokeStyle) -> some Shape { Circle() }
    public func strokeBorder<S: ShapeStyle>(_ s: S, lineWidth: CGFloat = 1) -> some View { Circle() }
    public func trim(from: CGFloat = 0, to: CGFloat = 1) -> some Shape { Circle() }
    public func fill<S: ShapeStyle>(_ s: S) -> some View { Circle() } }
public struct Circle: Shape { public nonisolated init() {} }
public struct Capsule: Shape { public init(style: RoundedCornerStyle = .continuous) {} }
public struct Rectangle: Shape { public init() {} }
public enum RoundedCornerStyle { case circular, continuous }
public struct RoundedRectangle: Shape { public init(cornerRadius: CGFloat, style: RoundedCornerStyle = .continuous) {} }
extension Shape where Self == Circle { public static var circle: Circle { Circle() } }
extension Shape where Self == Capsule { public static var capsule: Capsule { Capsule() } }
public struct Font: Hashable, Sendable { public enum Weight { case light, regular, medium, semibold, bold, heavy }; public enum Design { case `default`, rounded, monospaced, serif }
    public static let body = Font(), subheadline = Font(), headline = Font(), caption = Font(), caption2 = Font(), footnote = Font(), title = Font(), title2 = Font(), title3 = Font(), callout = Font()
    public static func system(size: CGFloat, weight: Weight? = nil, design: Design? = nil) -> Font { Font() }
    public func weight(_ w: Weight) -> Font { self }; public func monospacedDigit() -> Font { self } }
public struct Animation: Equatable, Sendable { public static func easeInOut(duration: Double) -> Animation { Animation() }; public static func easeOut(duration: Double) -> Animation { Animation() }; public static let `default` = Animation(), snappy = Animation(), smooth = Animation(); public func delay(_ d: Double) -> Animation { self } }
public struct AnyTransition { public static let opacity = AnyTransition(), identity = AnyTransition(); public static func scale(scale: CGFloat) -> AnyTransition { AnyTransition() }; public func combined(with t: AnyTransition) -> AnyTransition { t } }
public struct Angle { public static func degrees(_ d: Double) -> Angle { Angle() } }
public struct Glass { public static let regular = Glass(), clear = Glass(); public func interactive(_ b: Bool = true) -> Glass { self }; public func tint(_ c: Color?) -> Glass { self } }
public enum Visibility { case automatic, visible, hidden }
public struct AccessibilityChildBehavior { public static let combine = Self(), ignore = Self(), contain = Self() }
public struct AccessibilityTraits: OptionSet, Sendable { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }; public static let isButton = Self(rawValue: 1), isHeader = Self(rawValue: 2), isSelected = Self(rawValue: 4), isImage = Self(rawValue: 8) }
public struct PlainButtonStyle {}
extension PlainButtonStyle { }
public protocol PrimitiveButtonStyle {}
extension PlainButtonStyle: PrimitiveButtonStyle {}
extension PrimitiveButtonStyle where Self == PlainButtonStyle { public static var plain: PlainButtonStyle { PlainButtonStyle() } }
public struct CoordinateSpace {}
@MainActor @discardableResult public func withAnimation<R>(_ a: Animation? = .default, _ b: () throws -> R) rethrows -> R { try b() }

extension View {
    public func environment<V>(_ k: WritableKeyPath<EnvironmentValues, V>, _ v: V) -> some View { self }
    public func confirmationDialog<S: StringProtocol, A: View, M: View>(_ t: S, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic, @ViewBuilder actions: () -> A, @ViewBuilder message: () -> M) -> some View { self }
    public func confirmationDialog<S: StringProtocol, A: View, M: View, T>(_ t: S, isPresented: Binding<Bool>, titleVisibility: Visibility = .automatic, presenting: T?, @ViewBuilder actions: (T) -> A, @ViewBuilder message: (T) -> M) -> some View { self }
    public func alert<S: StringProtocol, A: View, M: View>(_ t: S, isPresented: Binding<Bool>, @ViewBuilder actions: () -> A, @ViewBuilder message: () -> M) -> some View { self }
    public func alert<S: StringProtocol, A: View, M: View, T>(_ t: S, isPresented: Binding<Bool>, presenting: T?, @ViewBuilder actions: (T) -> A, @ViewBuilder message: (T) -> M) -> some View { self }
    public func accessibilityLabel<S: StringProtocol>(_ s: S) -> some View { self }
    public func accessibilityValue<S: StringProtocol>(_ s: S) -> some View { self }
    public func accessibilityHint<S: StringProtocol>(_ s: S) -> some View { self }
    public func accessibilityIdentifier(_ s: String) -> some View { self }
    public func accessibilityHidden(_ b: Bool) -> some View { self }
    public func accessibilityAddTraits(_ t: AccessibilityTraits) -> some View { self }
    public func accessibilityElement(children: AccessibilityChildBehavior = .ignore) -> some View { self }
    public func accessibilityAction<S: StringProtocol>(named: S, _ h: @escaping () -> Void) -> some View { self }
    public func font(_ f: Font?) -> some View { self }
    public func fontWeight(_ f: Font.Weight?) -> some View { self }
    public func monospacedDigit() -> some View { self }
    public func foregroundStyle<S: ShapeStyle>(_ s: S) -> some View { self }
    public func tint(_ c: Color?) -> some View { self }
    public func padding(_ e: Edge.Set = .all, _ n: CGFloat? = nil) -> some View { self }
    public func padding(_ n: CGFloat) -> some View { self }
    public func frame(width: CGFloat? = nil, height: CGFloat? = nil, alignment: Alignment = .center) -> some View { self }
    public func frame(minWidth: CGFloat? = nil, idealWidth: CGFloat? = nil, maxWidth: CGFloat? = nil, minHeight: CGFloat? = nil, idealHeight: CGFloat? = nil, maxHeight: CGFloat? = nil, alignment: Alignment = .center) -> some View { self }
    public func fixedSize(horizontal: Bool = true, vertical: Bool = true) -> some View { self }
    public func rotationEffect(_ a: Angle) -> some View { self }
    public func scaleEffect(_ a: CGFloat) -> some View { self }
    public func offset(x: CGFloat = 0, y: CGFloat = 0) -> some View { self }
    public func animation<V: Equatable>(_ a: Animation?, value: V) -> some View { self }
    public func transition(_ t: AnyTransition) -> some View { self }
    public func opacity(_ o: Double) -> some View { self }
    public func shadow(color: Color = .black, radius: CGFloat, x: CGFloat = 0, y: CGFloat = 0) -> some View { self }
    public func background<V: View>(_ v: V) -> some View { self }
    public func background<V: View>(alignment: Alignment = .center, @ViewBuilder content: () -> V) -> some View { self }
    public func overlay<V: View>(alignment: Alignment = .center, @ViewBuilder content: () -> V) -> some View { self }
    public func contentShape<S: Shape>(_ s: S) -> some View { self }
    public func clipShape<S: Shape>(_ s: S) -> some View { self }
    public func glassEffect<S: Shape>(_ g: Glass = .regular, in s: S) -> some View { self }
    public func buttonStyle<S: PrimitiveButtonStyle>(_ s: S) -> some View { self }
    public func allowsHitTesting(_ b: Bool) -> some View { self }
    public func lineLimit(_ n: Int?) -> some View { self }
    public func multilineTextAlignment(_ a: TextAlignment) -> some View { self }
    public func contextMenu<V: View>(@ViewBuilder menuItems: () -> V) -> some View { self }
    public func menuOrder(_ m: Int) -> some View { self }
    public func disabled(_ b: Bool) -> some View { self }
    public func zIndex(_ d: Double) -> some View { self }
    public func onTapGesture(count: Int = 1, perform: @escaping () -> Void) -> some View { self }
    public func onAppear(perform: (() -> Void)? = nil) -> some View { self }
    public func onChange<V: Equatable>(of v: V, initial: Bool = false, _ f: @escaping (V, V) -> Void) -> some View { self }
    public func onChange<V: Equatable>(of v: V, initial: Bool = false, _ f: @escaping () -> Void) -> some View { self }
    public func task<T: Equatable>(id: T, priority: TaskPriority = .userInitiated, _ f: @escaping @Sendable @isolated(any) () async -> Void) -> some View { self }
    public func task(priority: TaskPriority = .userInitiated, _ f: @escaping @Sendable @isolated(any) () async -> Void) -> some View { self }
}
