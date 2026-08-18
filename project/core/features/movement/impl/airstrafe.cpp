#include <pch/pch.hpp>
#include <core/systems/systems.hpp>
#include <core/settings.hpp>
#include "../movement.hpp"
#include <numbers>
#include <cmath>
#include <algorithm>

namespace features::movement {

    static float normalize_yaw(float a) {
        while (a > 180.f) a -= 360.f;
        while (a < -180.f) a += 360.f;
        return a;
    }

    // ========================================================================
    // ФУНКЦИЯ ДЛЯ ДИНАМИЧЕСКОГО ЧТЕНИЯ CVAR'ОВ
    // ========================================================================
    // Так как g_cvar не найден, замени вызов внутри на свой интерфейс.
    // Обычно это что-то вроде: interfaces::cvar->find_var(name)->get<float>()
    static float get_cvar_float(const char* name, float fallback) {
        // ПРИМЕР (раскомментируй и поправь под свой билд, когда найдешь интерфейс):
        // auto* var = interfaces::cvar->find_var(name);
        // return var ? var->get<float>() : fallback;

        // ВРЕМЕННО: возвращаем фоллбэк, чтобы код успешно скомпилировался
        return fallback;
    }
    // ========================================================================

    void airstrafe::on_create_move(systems::input::usercmd* cmd) {
        if (!cmd) return;

        auto* base = cmd->csgo_user_cmd.mutable_base();
        if (!base) return;

        const auto& pre = systems::g_prediction.pre();
        const bool grounded = (pre.flags & cstypes::entity_flags::on_ground) != 0;

        if (grounded) return;
        if (!settings::g_movement.airstrafe.value) return;

        const auto local = systems::g_local.get();
        if (!local.pawn) return;

        auto* subtick_moves = base->mutable_subtick_moves();
        if (!subtick_moves) return;

        const auto vel = pre.networked_velocity;
        const float speed = std::sqrtf(vel.x * vel.x + vel.y * vel.y);

        if (speed < 15.0f) return;

        // 1. ЖЕСТКО ЗАЖИМАЕМ W (IN_FORWARD)
        cmd->buttons.value |= cstypes::command_buttons::in_forward;
        cmd->buttons.value_changed |= cstypes::command_buttons::in_forward;

        // 2. Находим максимальный when среди уже существующих сабтиков (от bhop)
        float start_when = 0.0f;
        for (int i = 0; i < base->subtick_moves_size(); ++i) {
            const auto* existing = base->mutable_subtick_moves(i);
            if (existing && existing->when() > start_when) {
                start_when = existing->when();
            }
        }

        if (start_when >= 0.9f) return;

        // 3. ПОЛУЧАЕМ ЗНАЧЕНИЯ С СЕРВЕРА
        // Если найдешь свой интерфейс cvar, поменяй тело функции get_cvar_float выше.
        const float sv_airaccelerate = get_cvar_float("sv_airaccelerate", 12.0f);
        const float sv_maxspeed = get_cvar_float("sv_maxspeed", 260.0f);

        const float accel = sv_airaccelerate * sv_maxspeed * cstypes::tick_interval;

        // Оптимальный угол (asin(accel / speed))
        float optimal_angle = std::asinf(std::clamp(accel / speed, 0.0f, 1.0f)) * (180.0f / std::numbers::pi_v<float>);
        optimal_angle = std::clamp(optimal_angle, 0.5f, 45.0f);

        const float vel_yaw = std::atan2f(vel.y, vel.x) * (180.0f / std::numbers::pi_v<float>);
        const float view_yaw = base->viewangles()->y();

        float vel_delta = normalize_yaw(vel_yaw - view_yaw);

        float target_yaw;
        if (vel_delta > 0.0f) {
            target_yaw = vel_yaw - optimal_angle;
            cmd->buttons.value |= cstypes::command_buttons::in_moveleft;
        }
        else {
            target_yaw = vel_yaw + optimal_angle;
            cmd->buttons.value |= cstypes::command_buttons::in_moveright;
        }

        float total_yaw_delta = normalize_yaw(target_yaw - view_yaw);

        // 4. Распределяем изменение yaw на сабтики (6 шагов - идеально для Source 2)
        constexpr int steps = 6;
        const float range = 1.0f - start_when;
        const float step_dt = range / static_cast<float>(steps + 1);

        float yaw_step = total_yaw_delta / static_cast<float>(steps);

        for (int i = 0; i < steps; ++i) {
            auto* step = systems::g_input.acquire_subtick_step(subtick_moves);
            if (!step) break;

            const float when = start_when + static_cast<float>(i + 1) * step_dt;

            if (when >= 1.0f) break;

            step->set_when(when);

            // ГЛАВНОЕ: Меняем yaw через yaw_delta
            step->set_yaw_delta(yaw_step);

            // Дублируем кнопки в сабтики
            step->set_button(cstypes::command_buttons::in_forward);
            step->set_pressed(true);
        }
    }

    void airstrafe::store_angles() {}

} // namespace features::movement