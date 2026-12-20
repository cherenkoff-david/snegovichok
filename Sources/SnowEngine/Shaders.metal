#include <metal_stdlib>
using namespace metal;

struct Snowflake {
    float2 position;
    float2 velocity;
    float radius;
    float phase;
    float stuck;      // 1.0 = снежинка лежит на кромке окна (сугроб)
    float stuckTime;  // сколько секунд уже лежит
    float fade;       // 1 = норма; сброшенный котёнком снег быстро убывает к 0
    float depth;      // 0 = далеко, 1 = близко (параллакс/объём)
};

struct SnowUniforms {
    float2 viewportSize;
    float topInset;   // высота панели меню/notch — снег не входит в эту полосу
    float deltaTime;
    float time;
    float2 windVector;
    float gravity;
    float collisionBias;
    // 1 = режим «снеговик»: снег не тает, копится шапкой. 0 = «талый» режим.
    float accumulateOnly;
    // Зоны, «выметенные» котёнком (drawable px: minX,minY,maxX,maxY).
    // Лежащий снег внутри них снова падает (уходит в респавн).
    // sweepMeta.x = число валидных прямоугольников (0…4); .yzw — выравнивание.
    float4 sweepMeta;
    float4 sweepRects[4];
    // Порыв ветра при перетаскивании окна: origin.xy, dir.xy (направление),
    // strength, radius (в drawable px). strength 0 — порыва нет.
    float4 gustOriginDir;
    float4 gustStrengthRadius;
};

struct Rect {
    float minX;
    float minY;
    float maxX;
    float maxY;
};

kernel void simulateFlakes(
    device Snowflake *flakes [[buffer(0)]],
    constant SnowUniforms &u [[buffer(1)]],
    constant Rect *ledges [[buffer(2)]],
    constant Rect *bodies [[buffer(3)]],
    uint id [[thread_position_in_grid]]
) {
    Snowflake f = flakes[id];
    float dt = u.deltaTime;

    // Качание уменьшено: при горизонтальном ветре (|wind| до 0.4 * 40 = 16 px/с)
    // амплитуда 6 px больше не «съедает» направление.
    // Отдельные составляющие: базовая гравитация всегда вниз, ветер — отдельный
    // горизонтальный вектор (не смешиваем с «юг/север»). Качание минимальное,
    // чтобы направление не терялось.
    // Всегда лёгкое боковое качание: даже при «штиле» снег не падает строго
    // вертикально. Две гармоники разных частот дают нелинейный «живой» дрейф.
    // ПАРАЛЛАКС по глубине: дальние (depth→0) снежинки медленнее и меньше
    // качаются/сносятся ветром, ближние (depth→1) — быстрее и сильнее.
    // parallax = 0.45 (далеко) … 1.55 (близко).
    float parallax = mix(0.45, 1.55, f.depth);
    float sway = (sin(u.time * 1.15 + f.phase) * 9.0
                + sin(u.time * 2.7 + f.phase * 1.9) * 4.0) * parallax;
    float windX = (u.windVector.x * 200.0) * parallax + sway;
    // У вертикальной составляющей ветра уменьшенный вес: она усиливает/ослабляет
    // падение, но не переворачивает его (снег не должен лететь вверх).
    float windY = u.windVector.y * 60.0;
    // Скорость падения масштабируется глубиной: дальние падают медленно.
    float gravY = (u.gravity * (0.6 + f.radius * 0.2)) * parallax + windY;

    // ПОРЫВ ВЕТРА при перетаскивании окна: в зоне порыва снег «вихрится» —
    // отклоняется по направлению drag + лёгкий поворот вокруг центра + подъём.
    // Лежащие снежинки срываются с кромки.
    if (u.gustStrengthRadius.x > 0.001) {
        float2 gOrigin = u.gustOriginDir.xy;
        float2 gDir = u.gustOriginDir.zw;
        float gStrength = u.gustStrengthRadius.x;
        float gRadius = max(1.0, u.gustStrengthRadius.y);
        float2 dvec = f.position - gOrigin;
        float dist = length(dvec);
        float falloff = clamp(1.0 - dist / gRadius, 0.0, 1.0);
        float falloff2 = falloff * falloff;
        // Направление вдоль drag + перпендикуляр (вихрь) + вверх.
        float2 perp = float2(-dvec.y, dvec.x) / max(1.0, dist);
        float2 gustVel = gDir * gStrength * falloff2
                       + perp * gStrength * 0.5 * falloff2;
        // Ограничиваем «скорость вихря», чтобы снежинки не телепортировались,
        // а заметно увлекались потоком.
        float gmag = length(gustVel);
        float gcap = 900.0;
        if (gmag > gcap) { gustVel *= gcap / gmag; }
        windX += gustVel.x;
        // Подъём вверх (снег «взвивается») + вертикальная составляющая drag.
        gravY += gustVel.y - gStrength * 0.35 * falloff2;
        // Срываем лежащий снег в зоне порыва.
        if (f.stuck > 0.5 && falloff > 0.04) {
            f.stuck = 0.0;
            f.stuckTime = 0.0;
            f.velocity = float2(gustVel.x, gustVel.y - 120.0 * falloff2);
            f.position = f.position + float2(gDir.x, gDir.y) * 2.0;
            flakes[id] = f;
            return;
        }
    }

    bool stuck = f.stuck > 0.5;

    // ПЛАВНОЕ ТАЯНИЕ внутри тела активного окна. Снежинка, попавшая в тело
    // окна, НЕ телепортируется, а плавно гаснет (~0.45 с), будто тает, и лишь
    // потом уходит в респавн. Признак «тает в окне» — f.stuck < 0.
    // Ищем, в каком теле окна снежинка находится.
    int bodyHit = -1;
    for (uint bi = 0; bi < 32u; ++bi) {
        Rect b = bodies[bi];
        if (b.minY < 0.0 || b.maxX <= b.minX || b.maxY <= b.minY) { continue; }
        if (f.position.x >= b.minX && f.position.x <= b.maxX &&
            f.position.y > b.minY + 2.0 && f.position.y < b.maxY) { bodyHit = int(bi); break; }
    }
    if (bodyHit >= 0) {
        if (f.stuck > -0.5) {
            // Начинаем таяние: помечаем, запоминаем «жизнь».
            f.stuck = -1.0;
            f.stuckTime = 0.0;
            flakes[id] = f;
            return;
        }
        // Уже тает: уменьшаем «жизнь», держим почти на месте (чуть вниз).
        f.stuckTime += dt / 0.45;
        f.position.y += gravY * dt * 0.15;
        if (f.stuckTime >= 1.0) {
            float hB = max(1.0, u.viewportSize.y);
            float topB = max(0.0, u.topInset);
            float seedB = f.phase * 12.9898 + u.time * 78.233;
            float hxB = fract(sin(seedB) * 43758.5453);
            float hyB = fract(sin(seedB + 1.2345) * 24634.6345);
            f.position = float2(hxB * max(1.0, u.viewportSize.x),
                                topB - 8.0 - hyB * (hB * 2.0));
            f.stuck = 0.0;
            f.stuckTime = 0.0;
            f.fade = 1.0;
            f.velocity = float2(windX, gravY);
        }
        flakes[id] = f;
        return;
    } else if (f.stuck < -0.5) {
        // Вышла из всех окон во время таяния — продолжаем падать.
        f.stuck = 0.0;
        f.stuckTime = 0.0;
        flakes[id] = f;
        return;
    }

    // Котёнок «выметает» снег по пути: лежащий снег внутри sweep-зоны
    // перестаёт лежать и БЫСТРО ТАЕТ. Сброшенные снежинки получают fade < 1:
    // падают ускоренно и стремительно испаряются, чтобы не загораживать окно.
    if (stuck && u.sweepMeta.x > 0.5) {
        int sc = int(u.sweepMeta.x);
        for (int si = 0; si < 4; ++si) {
            if (si >= sc) { break; }
            float4 sr = u.sweepRects[si];
            if (f.position.x >= sr.x && f.position.x <= sr.z &&
                f.position.y >= sr.y && f.position.y <= sr.w) {
                f.stuck = 0.0;
                f.stuckTime = 0.0;
                // Сброшенный снег падает чуть быстрее обычного (×1.8) и тает
                // за ~0.9 с — заметно исчезает быстрее обычного, но глаз успевает
                // увидеть, как он ссыпается с кромки.
                f.velocity = float2(windX * 0.6, gravY * 1.8);
                f.fade = 0.999;             // включаем ускоренное таяние с этого кадра
                float push = (fmod(f.phase * 11.0, 1.0) - 0.5) * 8.0;
                f.position = float2(f.position.x + push, f.position.y + 6.0);
                flakes[id] = f;
                return;
            }
        }
    }

    // «Талый» сброшенный снег: fade убывает за ~0.9 с, падает чуть быстрее
    // обычного и уменьшается — исчезает, но не мгновенно, чтобы глаз успел
    // увидеть ссыпание. По достижении fade 0 — уходит в обычный нижний респавн.
    bool isMelting = f.fade < 1.0;
    if (isMelting) {
        f.fade -= dt / 0.9;
        float scale = clamp(f.fade, 0.0, 1.0);
        f.radius = 1.4 * scale + 1.0;   // к концу жизни мельчает, но видима дольше
        f.position = float2(f.position.x + windX * 0.6 * dt,
                            f.position.y + gravY * 1.8 * dt);
        if (f.fade <= 0.0) {
            // Талая снежинка «испарилась». Возвращаем её СВЕРХУ кадра (как обычный
            // респавн), но X и глубину появления берём из некоррелированного хэша
            // (phase × time), а не из fmod(phase*k) — иначе тысячи одновременно
            // растаявших снежинок появляются вверху дугой/«причёсанным» паттерном.
            // Разброс по большой off-screen глубине (до 2× высоты) разводит их по
            // времени входа, поэтому сверху нет сплошной арки.
            float wM = max(1.0, u.viewportSize.x);
            float hM = max(1.0, u.viewportSize.y);
            float topM = max(0.0, u.topInset);
            float seed = f.phase * 12.9898 + u.time * 78.233;
            float hx = fract(sin(seed) * 43758.5453);
            float hy = fract(sin(seed + 1.2345) * 24634.6345);
            // X — по всей ширине, Y — над верхом кадра, растянут до 2 высот:
            // снежинки входят в кадр в разное время, без синхронной «арки».
            f.position = float2(hx * wM,
                                topM - 8.0 - hy * (hM * 2.0));
            f.velocity = float2(windX, gravY);
            f.fade = 1.0;
            f.radius = 1.4 + fmod(f.phase * 71.0 + u.time * 0.13, 1.0) * 2.2;
            f.stuck = 0.0;
            f.stuckTime = 0.0;
        }
        flakes[id] = f;
        return;
    }

    // Снег копится шапкой (а не в одну линию): высота шапки над кромкой
    // не более ~12 px. Снежинки, которые хотят лечь на кромку, распределяются
    // по высоте хешем от фазы; так формируется «шапка» и на окне, и на доке.
    float ledgeThickness = 24.0;

    float newX = f.position.x + windX * dt;
    float newY = f.position.y;

    if (stuck) {
        // Лёжа на кромке — просто едет по X (ветер), но с малым коэффициентом,
        // чтобы снег не «уезжал» через всю кромку за секунду.
        newX = f.position.x + windX * dt * 0.3;
        f.stuckTime += dt;
        // «Таяние» шапки: последние 2 с жизни снежинка уменьшается в размере
        // (визуально испаряется), а не исчезает рывком. Начальный радиус
        // восстанавливаем при вылете — см. respawn ниже.

        // Ограничение накопления: снежинка «соскальзывает» после нескольких секунд.
        // Чем больше радиус, тем быстрее скатывается — крупные скатываются первыми.
        // Сугроб живёт дольше и толще: длинный «шапочный» период лежания,
        // с персональным хешем на каждую снежинку, чтобы не сыпался разом.
        // На кромке снежинка может лежать до 8 + 9 = 17 с. Это «шапка»:
        // плотный слой не рассыпается сразу, а держится, как снег на подоконнике.
        // В режиме «снеговик» она не сходит вовсе — накапливаем до толстого слоя.
        float slideAfter = (u.accumulateOnly > 0.5)
            ? 1e9
            : 15.0 + fmod(f.phase * 0.37, 18.0) - f.radius * 0.3;
        // Нижний сугроб: снежинки у самого низа экрана рециркулируют
        // через фиксированное время в ЛЮБОМ режиме — иначе все частицы
        // осели бы внизу и снегопад «вымер» бы.
        bool isBottomBank = f.position.y > u.viewportSize.y - 40.0;
        if (isBottomBank) {
            slideAfter = 9.0 + fmod(f.phase * 0.61, 8.0);
        }
        // За 2 с до схода плавно «испаряем» снежинку.
        float meltStart = slideAfter - 2.0;
        if (f.stuckTime > meltStart && slideAfter > 2.0) {
            float melt = clamp(1.0 - (f.stuckTime - meltStart) / 2.0, 0.15, 1.0);
            // radius используем прямо, без отдельного поля «baseR», т.к. при
            // респавне/сходе создаём новую снежинку со свежим радиусом.
            f.radius = f.radius * (0.85 + melt * 0.15);
        }
        if (f.stuckTime > slideAfter) {
            stuck = false;
            f.stuck = 0.0;
            f.stuckTime = 0.0;
            if (isBottomBank) {
                // Нижний сугроб «перерождается»: уходим наверх, чтобы снегопад
                // продолжался (а не застревал у низа навсегда).
                float hB2 = max(1.0, u.viewportSize.y);
                float topB2 = max(0.0, u.topInset);
                float bandB2 = clamp(hB2 * 0.60, 1.0, max(1.0, hB2 - topB2));
                f.position = float2(fmod(f.phase * 977.0, max(1.0, u.viewportSize.x)),
                                    topB2 - 8.0 - fmod(f.phase * 5.31 + u.time * 0.29, bandB2));
                f.velocity = float2(windX, gravY);
                flakes[id] = f;
                return;
            }
            // Сдвигаем X по хешу от фазы, чтобы снежинка провалилась в «щель» сугроба
            // и не села обратно на ту же кромку в следующем кадре.
            float push = (fmod(f.phase * 13.0, 1.0) - 0.5) * 10.0;
            newX = f.position.x + push;
            // Проваливаемся сквозь кромку на несколько пикселей, но физической
            // телепортацией: шаг не больше одного кадра падения, иначе глаз
            // читает это как «рывок» вниз по экрану.
            newY = f.position.y + 2.0;
        } else {
            // Проверяем, на какой кромке лежим, и не сходим ли с неё по X.
            // Нижний сугроб не привязан к ledges-окнам — считаем его «на месте»,
            // если снежинка у низа экрана.
            bool stillOnLedge = isBottomBank;
            if (isBottomBank) { newY = f.position.y; }
            for (uint i = 0; i < 32u; ++i) {
                Rect r = ledges[i];
                if (r.minY < 0.0 || r.maxX <= r.minX || r.maxY <= r.minY) { continue; }
                if (newX >= r.minX && newX <= r.maxX &&
                    f.position.y >= r.minY - ledgeThickness - 1.0 &&
                    f.position.y <= r.minY + 2.0) {
                    stillOnLedge = true;
                    // Остаёмся на НАШЕМ слое (не «душим» до плоской линии).
                    newY = f.position.y;
                    break;
                }
            }
            if (!stillOnLedge) {
                // Снежинка сошла с кромки — снова падает.
                stuck = false;
                f.stuck = 0.0;
                f.stuckTime = 0.0;
                newY = f.position.y + gravY * dt;
            }
        }
    } else {
        newY = f.position.y + gravY * dt;

        // Тело окна — сплошная преграда: снег не рисуется поверх содержимого
        // и не «виден сквозь» более верхние окна. Поймали — сразу в респавн сверху.
        bool buried = false;
        for (uint i = 0; i < 32u; ++i) {
            Rect r = ledges[i];
            if (r.minY < 0.0 || r.maxX <= r.minX || r.maxY <= r.minY) { continue; }
            // Окно «погребает» снежинку только если до этого она была выше его верхней
            // границы. Иначе разрешаем садиться на верхнюю кромку дока, у которого
            // прямоугольник закрывает низ экрана и «поймал» бы снежинку до проверки.
            if (newX >= r.minX && newX <= r.maxX && newY > r.minY + 2.0 && newY < r.maxY
                && f.position.y <= r.minY + 2.0) {
                buried = true;
                break;
            }
        }
        if (buried) {
            // Снежинка, которая попала в тело окна, уходит в обычный респавн
            // сверху; это не «останавливает» снегопад, а лишь перезапускает
            // конкретную частицу. Ниже блок ниже применит её край.
            float hh = max(1.0, u.viewportSize.y);
            float topB = max(0.0, u.topInset);
            float bandB = clamp(hh * 0.18, 1.0, max(1.0, hh - topB));
            f.position = float2(fmod(f.position.x + 71.0, max(1.0, u.viewportSize.x)),
                                topB - 8.0 - fmod(f.phase * 5.17 + u.time * 0.23, bandB));
            f.stuck = 0.0;
            f.stuckTime = 0.0;
            f.velocity = float2(windX, gravY);
            flakes[id] = f;
            return;
        }

        // Проверка приземления на верхнюю кромку окна.
        for (uint i = 0; i < 32u; ++i) {
            Rect r = ledges[i];
            if (r.minY < 0.0 || r.maxX <= r.minX || r.maxY <= r.minY) { continue; }
            if (newX >= r.minX && newX <= r.maxX &&
                f.position.y <= r.minY + 2.0 && newY >= r.minY) {
                // Хашем по фазе: часть снежинок «ложится» на второй-третий слой
                // шапки, а не в одну линию. Так шапка получает толщину.
                float hFrac = fmod(f.phase * 7.13 + f.position.x * 0.017, 1.0);
                // НЕРАВНОМЕРНОСТЬ: высота шапки зависит от X — где-то сугробик
                // выше, где-то ниже (реалистичные бугры). Две гармоники по X.
                float bump = 0.55
                           + 0.30 * sin(f.position.x * 0.021)
                           + 0.15 * sin(f.position.x * 0.061 + 1.7);
                float localThickness = ledgeThickness * clamp(bump, 0.25, 1.4);
                newY = r.minY - hFrac * localThickness;
                stuck = true;
                f.stuck = 1.0;
                f.stuckTime = 0.0;
                break;
            }
        }
    }

    f.position = float2(newX, newY);
    f.velocity = float2(windX, stuck ? 0.0 : gravY);


    // Если снежинка оказалась под окном (окно переехало/раскрылось поверх неё) —
    // убираем её в респавн, чтобы не было артефактов «сквозь» окна.
    for (uint i = 0; i < 32u; ++i) {
        Rect r = ledges[i];
        if (r.minY < 0.0 || r.maxX <= r.minX || r.maxY <= r.minY) { continue; }
        if (f.position.x > r.minX && f.position.x < r.maxX &&
            f.position.y > r.minY + 2.0 && f.position.y < r.maxY) {
            // Убираем снег с содержимого окна: отправляем далеко за нижнюю границу,
            // его тут же подхватит обычный респавн снизу — без «прыжка» вверх по экрану,
            // который читался как быстрый вертикальный мусор.
            float hh = max(1.0, u.viewportSize.y);
            f.position = float2(fmod(f.position.x, max(1.0, u.viewportSize.x)), hh + 20.0);
            f.velocity = float2(windX, gravY);
            f.stuck = 0.0;
            f.stuckTime = 0.0;
            flakes[id] = f;
            return;
        }
    }

    // Дошла до НИЗА кадра — ложится в сугроб у нижней кромки экрана и
    // накапливается там (а не исчезает). Снежинка «прилипает» чуть выше низа,
    // с неравномерной высотой по X (хеш) — образуется снежный валик. Затем
    // через bottomLinger секунд она уходит в респавн наверх: сугроб остаётся
    // плотным, но снег продолжает циркулировать, не забивая экран целиком.
    if (f.position.y > u.viewportSize.y + 8.0) {
        float h = max(1.0, u.viewportSize.y);
        // Неравномерная высота валика по X: 0…1 (макс ~34 drawable px высотою).
        float bumpN = 0.5 + 0.5 * sin(f.position.x * 0.019 + 0.7);
        float bumpN2 = 0.5 + 0.5 * sin(f.position.x * 0.053 + 2.1);
        float edge = clamp(bumpN * 0.65 + bumpN2 * 0.35, 0.0, 1.0);
        float hFrac = fmod(f.phase * 7.13, 1.0);
        float bankDepth = (6.0 + edge * 26.0) * hFrac;   // до ~32 px вглубь
        f.position = float2(f.position.x, h - bankDepth);
        f.velocity = float2(0, 0);
        f.stuck = 1.0;
        f.stuckTime = 0.0;
        // Нижний сугроб тает/возвращается независимо от режима, чтобы снег
        // не «вымирал» внизу: через bottomLinger секунд — наверх.
        // Признак нижнего сугроба: stuckTime отсчитывается от 0, порог мал.
        f.radius = 1.4 + fmod(f.phase * 71.0, 1.0) * 2.2;
    }
    // Обёртка по X: снежинка, вылетевшая за край, появляется с противоположной стороны.
    // Раньше это делалось с "+-8", но вместе с `sway` давало «наклонный дрейф» —
    // снег скапливался в одной части экрана.
    // Также независимо от этого — wrap при x < 0 / x > w.
    if (f.position.x < 0.0) {
        f.position.x = fmod(f.position.x, max(1.0, u.viewportSize.x)) + u.viewportSize.x;
    } else if (f.position.x >= u.viewportSize.x) {
        f.position.x = fmod(f.position.x, max(1.0, u.viewportSize.x));
    }
    flakes[id] = f;
}

struct SnowVertexOut {
    float4 position [[position]];
    float4 color;
    float pointSize [[point_size]];
};

vertex SnowVertexOut snowVertex(
    uint id [[vertex_id]],
    const device Snowflake *flakes [[buffer(0)]],
    constant SnowUniforms &u [[buffer(1)]]
) {
    Snowflake f = flakes[id];
    SnowVertexOut out;
    float2 ndc;
    ndc.x = (f.position.x / max(1.0, u.viewportSize.x)) * 2.0 - 1.0;
    ndc.y = 1.0 - (f.position.y / max(1.0, u.viewportSize.y)) * 2.0;
    out.position = float4(ndc, 0.0, 1.0);
    // Прячем снежинки над видимой областью (респавн-полоса, top inset):
    // иначе их видно в меню-баре во время входа в кадр.
    bool hidden = f.position.y < u.topInset - 8.5 || f.position.y > u.viewportSize.y + 8.5;
    // Минимальный размер частицы заметно крупнее прежнего: 6 px вместо 4.
    // На M1/Metal point-size ограничен 511 px, но маленькие частицы легко
    // «замываются» сглаживанием; 6 px дают стабильную видимость.
    // Объём/параллакс: дальние (depth→0) мельче и тусклее, ближние крупнее/ярче.
    // sizeScale = 0.55 (далеко) … 1.5 (близко).
    float sizeScale = mix(0.55, 1.5, f.depth);
    float alphaScale = mix(0.35, 1.0, f.depth);   // воздушная перспектива
    // Таяние внутри окна (f.stuck < 0): плавно гасим по «жизни» stuckTime 0→1,
    // снежинка мягко растворяется, почти не двигаясь.
    if (f.stuck < -0.5) {
        float life = clamp(f.stuckTime, 0.0, 1.0);
        float meltAlpha = (1.0 - life);
        alphaScale *= meltAlpha * meltAlpha;   // быстро к концу — «растаяла»
        sizeScale *= mix(0.5, 1.0, meltAlpha);  // и чуть уменьшается
    }
    out.color = hidden ? float4(1.0, 1.0, 1.0, 0.0) : float4(1.0, 1.0, 1.0, alphaScale);
    // 8-лучевая снежинка; размер зависит от глубины (ближние крупнее).
    out.pointSize = hidden ? 0.0 : max(6.0, f.radius * 3.8 * sizeScale);
    return out;
}

// Снежинка-звёздочка (6 лучей) вместо кружка.
fragment float4 snowFragment(SnowVertexOut in [[stage_in]],
                             float2 pointCoord [[point_coord]]) {
    float2 c = pointCoord - 0.5;      // -0.5..0.5
    float r = length(c) * 2.0;        // 0 в центре, ~1 у края
    float ang = atan2(c.y, c.x);

    // 8 лучей. Лучи ТОЛСТЫЕ: между ними лишь небольшие «выемки», поэтому
    // снежинка выглядит почти кружком, но с зубчатой звёздчатой кромкой.
    float lobes = 0.5 + 0.5 * cos(ang * 8.0);
    float arm = pow(lobes, 2.0);      // мягче → лучи толще

    // Вдоль луча радиус = 1, между лучами — 0.68 (небольшая выемка, не «звезда
    // с тонкими спицами»). Так форма читается как снежинка, а не диск.
    float rayLen = mix(0.68, 1.0, arm);
    float shape = smoothstep(rayLen + 0.04, rayLen - 0.10, r);

    // Плотное ядро-«узелок».
    float core = smoothstep(0.34, 0.12, r);

    float alpha = max(shape, core);
    if (alpha <= 0.03) { discard_fragment(); }

    float4 color = in.color;
    color.a *= clamp(alpha * 1.05 + core * 0.5, 0.0, 1.0);
    return color;
}


// ─── Рисование котёнка и снеговика (спрайты из простых фигур) ────────────────

struct SpriteVertex {
    float2 position;   // в drawable-пикселях, top-left
    float4 color;
    float size;        // радиус кругового «пятна» (px); 0 — квадратик
    float kind;        // 0 = круг, 1 = фигура (углы будут прямыми через квадрат)
};

struct SpriteUniforms {
    float2 viewportSize;
};

struct SpriteVertexOut {
    float4 position [[position]];
    float4 color;
    float pointSize [[point_size]];
};

vertex SpriteVertexOut spriteVertex(
    uint id [[vertex_id]],
    const device SpriteVertex *verts [[buffer(0)]],
    constant SpriteUniforms &u [[buffer(1)]]
) {
    SpriteVertex v = verts[id];
    SpriteVertexOut out;
    // Квады: каждый спрайт = 6 вершин (2 треугольника). Вершина 0..2 = левый
    // треугольник, 3..5 = правый. Локальные UV задаём в точке шейдера через
    // point_coord, поэтому pointSize здесь — размер стороны квадрата.
    // Способ простой: рисуем point-quad с размером size; в Metal point-size
    // ограничен 511 px у некоторых GPU. Если нужно больше — увеличивайте
    // size через несколько перекрывающихся point-спрайтов (см. Snowman).
    float2 ndc;
    ndc.x = (v.position.x / max(1.0, u.viewportSize.x)) * 2.0 - 1.0;
    ndc.y = 1.0 - (v.position.y / max(1.0, u.viewportSize.y)) * 2.0;
    out.position = float4(ndc, 0.0, 1.0);
    out.color = v.color;
    out.pointSize = clamp(v.size, 1.0, 500.0);
    return out;
}

fragment float4 spriteFragment(SpriteVertexOut in [[stage_in]],
                               float2 pointCoord [[point_coord]]) {
    float2 c = pointCoord - 0.5;
    float d = length(c) * 2.0;
    if (d > 1.0) { discard_fragment(); }
    float soft = smoothstep(1.0, 0.8, d);
    float4 color = in.color;
    color.a *= soft;
    return color;
}
