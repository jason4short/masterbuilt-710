import Foundation
import Observation
import UIKit
import UserNotifications

/// Watches probe temperatures for doneness alarms, keeps food warm when everything is done,
/// and schedules the wood-chip refill reminder.
///
/// Food alarms are checked by the app, so they only fire while it's running. The chip
/// reminder is a scheduled local notification and fires even if the app is closed.
@Observable
final class AlarmEngine {
    @ObservationIgnored private let config: CookConfig
    @ObservationIgnored private let model: SmokerModel
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var keepWarmApplied = false
    @ObservationIgnored private var keepWarmCheckedInitial = false
    @ObservationIgnored private var keepWarmTask: Task<Void, Never>?

    private static let smokeTrayID = "smoke-tray"

    init(config: CookConfig, model: SmokerModel) {
        self.config = config
        self.model = model
    }

    func start() {
        guard task == nil else { return }
        rescheduleSmokeTray()
        task = Task { [weak self] in
            while !Task.isCancelled {
                self?.evaluate()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func refilledSmokeTray() {
        config.smokeTrayRefilledAt = Date()
        rescheduleSmokeTray()
    }

    func rescheduleSmokeTray() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.smokeTrayID])
        guard config.alarms.smokeTrayEnabled, let refilled = config.smokeTrayRefilledAt else { return }
        let minutes = config.alarms.smokeTrayMinutes
        let due = refilled.addingTimeInterval(minutes * 60).timeIntervalSinceNow
        guard due > 1 else { return }
        let content = UNMutableNotificationContent()
        content.title = "Refill the wood chips"
        content.body = "It's been \(Int(minutes)) minutes since the last refill."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: due, repeats: false)
        center.add(UNNotificationRequest(identifier: Self.smokeTrayID, content: content, trigger: trigger),
                   withCompletionHandler: nil)
    }

    private func evaluate() {
        var foods = config.foods
        for f in foods.indices {
            let food = foods[f]
            for p in food.probes.indices {
                var probe = food.probes[p]
                guard let temp = model.probes[probe.number] else { continue }
                let where_ = food.probes.count > 1 ? " (\(probe.name.lowercased()))" : ""
                let nearF = probe.targetF - food.nearOffsetF
                if temp >= probe.targetF {
                    if !probe.doneFired {
                        probe.doneFired = true
                        probe.nearFired = true
                        if food.doneAlarm {
                            notify("\(food.type.emoji) \(food.title)\(where_) is done",
                                   "Probe \(probe.number) reads \(temp.degrees)F (target \(probe.targetF.degrees)F).")
                        }
                    }
                } else if temp >= nearF {
                    if !probe.nearFired {
                        probe.nearFired = true
                        if food.nearAlarm {
                            notify("\(food.type.emoji) \(food.title)\(where_) is almost done",
                                   "Probe \(probe.number) reads \(temp.degrees)F, \(Int(probe.targetF - temp))° to go.")
                        }
                    }
                } else if temp < nearF - 5 {
                    // Well below the warning point again (new cook, probe moved): re-arm.
                    probe.nearFired = false
                    probe.doneFired = false
                }
                foods[f].probes[p] = probe
            }
        }
        if foods != config.foods { config.foods = foods }
        keepWarm(foods)
    }

    private func keepWarm(_ foods: [FoodItem]) {
        let probed = foods.filter { !$0.probes.isEmpty }
        let allDone = !probed.isEmpty && probed.allSatisfy(\.isDone)
        if !keepWarmCheckedInitial {
            keepWarmCheckedInitial = true
            // Don't overwrite the smoker's target on app launch if foods were already done.
            if allDone { keepWarmApplied = true }
        }
        guard config.alarms.keepWarmEnabled, allDone else {
            keepWarmApplied = false
            return
        }
        guard model.powerOn, !keepWarmApplied, keepWarmTask == nil else { return }
        let holdF = config.alarms.keepWarmF
        keepWarmTask = Task { [weak self] in
            defer { self?.keepWarmTask = nil }
            do {
                try await self?.model.send(.setTarget(holdF))
                guard let self else { return }
                self.keepWarmApplied = true
                self.notify("All food is done", "Holding the smoker at \(holdF.degrees)F.")
            } catch {
                // Keep-warm wasn't confirmed; next evaluation can retry if still powered on.
            }
        }
    }

    private func notify(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil),
            withCompletionHandler: nil)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }
}
