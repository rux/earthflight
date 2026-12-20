import Foundation
import GameController

/// The bound gamepad: the first controller GameController offers with the
/// extended-gamepad profile. Earthflight was built around a Switch Pro, but the
/// profile names every element by position or role, never by the label printed
/// on it, so an Xbox or PlayStation controller maps the same way. The sticks and
/// held buttons are read once a frame through `currentInput`; the one-shot
/// buttons are reported as they are pressed.
@MainActor
final class Gamepad {
    /// The one-shot buttons, named for what they ask for.
    enum Button: CaseIterable {
        case jumpTo
        case cycleHeadUpDisplay
        case toggleOverhead
        case toggleOverheadFallback
        case resetView
        /// How large the wearer is. See `GiantMode`.
        case grow
        case shrink
    }

    private var onPress: (@MainActor (Button) -> Void)?
    private var observers: [NSObjectProtocol] = []
    // Matched by identity against GameController's live list, so the same
    // physical controller binds again through the new object GameController
    // hands out when it reconnects.
    private var boundController: GCController?
    private var warningDelay = EarthflightTuning.gamepadWarningDelaySeconds

    // NotificationCenter declares these observer blocks `@Sendable` and offers
    // no main-actor alternative, so Swift 6 will not let the notification's
    // `GCController` cross into this main-actor type. The blocks carry only the
    // signal, and the binding is reconciled against `GCController.controllers()`
    // on this side, which GCController.h asks callers to do anyway.
    //
    // `MainActor.assumeIsolated` is a checked assertion, not a suppression:
    // `queue: .main` runs the block on the main thread, and a main-thread post
    // is delivered synchronously.
    func start(onPress: @escaping @MainActor (Button) -> Void) {
        guard observers.isEmpty else {
            return
        }
        self.onPress = onPress
        observers = [Notification.Name.GCControllerDidConnect, .GCControllerDidDisconnect].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.reconcileBinding()
                }
            }
        }
        reconcileBinding()
    }

    /// Removes this instance's observers and handlers. Safe to call twice or
    /// without `start`.
    func stop() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers = []
        unbind()
        onPress = nil
    }

    /// Give the controller time to connect at launch. Later disconnects show immediately.
    func shouldShowWarning(deltaTime: TimeInterval) -> Bool {
        warningDelay -= deltaTime
        return warningDelay <= 0 && boundController == nil
    }

    /// This frame's input, or nil when no controller is bound.
    func currentInput() -> (flight: FlightInput, tilt: Float)? {
        guard let gamepad = boundController?.extendedGamepad else {
            return nil
        }
        // Either shoulder button climbs and either trigger descends; both of a
        // pair adds the boost.
        let climbing = gamepad.leftShoulder.isPressed || gamepad.rightShoulder.isPressed
        let descending = gamepad.leftTrigger.isPressed || gamepad.rightTrigger.isPressed
        let rightStick = Self.deadZoned(gamepad.rightThumbstick)
        let flight = FlightInput(
            leftStick: Self.deadZoned(gamepad.leftThumbstick),
            // Only yaw reaches flight, even when the stick is pushed diagonally.
            rightStick: [rightStick.x, 0],
            vertical: (climbing ? 1 : 0) - (descending ? 1 : 0),
            isBoosting: gamepad.leftThumbstickButton?.isPressed ?? false,
            isVerticalBoosting:
                (gamepad.leftShoulder.isPressed && gamepad.rightShoulder.isPressed) ||
                (gamepad.leftTrigger.isPressed && gamepad.rightTrigger.isPressed)
        )
        return (flight, rightStick.y)
    }

    /// One-shot actions already dismiss the intro in their press handlers.
    /// Include unused face buttons and D-pad directions as well as flight input.
    var hasHeldInput: Bool {
        guard let pad = boundController?.extendedGamepad else { return false }
        return pad.leftShoulder.isPressed || pad.rightShoulder.isPressed ||
            pad.leftTrigger.isPressed || pad.rightTrigger.isPressed ||
            pad.leftThumbstickButton?.isPressed == true ||
            pad.buttonB.isPressed || pad.buttonX.isPressed || pad.buttonY.isPressed ||
            pad.dpad.left.isPressed || pad.dpad.right.isPressed
    }

    /// The element behind each one-shot button. `buttonMenu` is the primary
    /// menu button and `buttonOptions` the secondary one: + and - on a Switch
    /// Pro.
    private static func element(
        for button: Button,
        on gamepad: GCExtendedGamepad
    ) -> GCControllerButtonInput? {
        switch button {
        case .jumpTo: gamepad.buttonMenu
        case .cycleHeadUpDisplay: gamepad.buttonOptions
        case .toggleOverhead: gamepad.buttons[GCInputButtonShare]
        case .toggleOverheadFallback: gamepad.buttonA
        case .resetView: gamepad.rightThumbstickButton
        case .grow: gamepad.dpad.up
        case .shrink: gamepad.dpad.down
        }
    }

    /// Releases a binding whose controller has gone, then binds the first
    /// extended gamepad if nothing is bound.
    private func reconcileBinding() {
        let connectedControllers = GCController.controllers()
        if let boundController,
           !connectedControllers.contains(where: { $0 === boundController }) {
            unbind()
        }
        for controller in connectedControllers {
            bind(controller)
        }
    }

    // The handlers below run on the main thread: GCDevice.h says `handlerQueue`
    // defaults to main, and this app never sets it. Each acts only on the
    // press, so holding a button does nothing more.
    private func bind(_ controller: GCController) {
        guard boundController == nil, let gamepad = controller.extendedGamepad else {
            return
        }
        boundController = controller
        print("Controller connected: vendor=\(controller.vendorName ?? "unknown"), category=\(controller.productCategory)")

        // Request Capture directly. Keep the bottom face button available
        // even if the system reserves Capture or omits it from the profile.
        gamepad.buttons[GCInputButtonShare]?.preferredSystemGestureState = .disabled
        for button in Button.allCases {
            Self.element(for: button, on: gamepad)?.pressedChangedHandler = { [weak self] _, _, pressed in
                if pressed { self?.onPress?(button) }
            }
        }
    }

    private func unbind() {
        guard let controller = boundController else {
            return
        }
        boundController = nil
        if let gamepad = controller.extendedGamepad {
            gamepad.buttons[GCInputButtonShare]?.preferredSystemGestureState = .enabled
            for button in Button.allCases {
                Self.element(for: button, on: gamepad)?.pressedChangedHandler = nil
            }
        }
        print("Controller disconnected.")
    }

    private static func deadZoned(_ stick: GCControllerDirectionPad) -> SIMD2<Float> {
        SIMD2(deadZoned(stick.xAxis.value), deadZoned(stick.yAxis.value))
    }

    /// Zero inside the dead zone, then rising from zero at its edge to one at
    /// full travel.
    private static func deadZoned(_ value: Float) -> Float {
        let deadZone = EarthflightTuning.controllerDeadZone
        guard abs(value) > deadZone else {
            return 0
        }
        return (abs(value) - deadZone) / (1 - deadZone) * (value < 0 ? -1 : 1)
    }
}
