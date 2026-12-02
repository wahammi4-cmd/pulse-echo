#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <dxgi1_2.h>
#include <wrl/client.h>
#include <wtsapi32.h>
#include <algorithm>
#include <cwctype>
#include <iostream>
#include <iomanip>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>

using Microsoft::WRL::ComPtr;
using Path = DISPLAYCONFIG_PATH_INFO;
using Mode = DISPLAYCONFIG_MODE_INFO;
struct Layout { std::vector<Path> paths; std::vector<Mode> modes; };

static Layout getLayout(UINT32 flags) {
    for (int attempt = 0; attempt < 4; ++attempt) {
        UINT32 paths = 0, modes = 0;
        if (GetDisplayConfigBufferSizes(flags, &paths, &modes) != ERROR_SUCCESS)
            throw std::runtime_error("Windows no permite consultar la topologia de pantallas.");
        Layout result{std::vector<Path>(paths), std::vector<Mode>(modes)};
        LONG rc = QueryDisplayConfig(flags, &paths, result.paths.data(), &modes, result.modes.data(), nullptr);
        if (rc == ERROR_INSUFFICIENT_BUFFER) continue;
        if (rc != ERROR_SUCCESS) throw std::runtime_error("Fallo al leer la configuracion de pantallas.");
        result.paths.resize(paths);
        result.modes.resize(modes);
        return result;
    }
    throw std::runtime_error("La configuracion de pantallas esta cambiando.");
}

static std::wstring targetId(const Path& path) {
    DISPLAYCONFIG_TARGET_DEVICE_NAME info{};
    info.header = {DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME, sizeof(info),
                   path.targetInfo.adapterId, path.targetInfo.id};
    if (DisplayConfigGetDeviceInfo(&info.header) != ERROR_SUCCESS) return L"";
    std::wstring id = info.monitorDevicePath;
    std::transform(id.begin(), id.end(), id.begin(), ::towlower);
    return id;
}

static std::wstring sourceName(const Path& path) {
    DISPLAYCONFIG_SOURCE_DEVICE_NAME info{};
    info.header = {DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, sizeof(info),
                   path.sourceInfo.adapterId, path.sourceInfo.id};
    return DisplayConfigGetDeviceInfo(&info.header) == ERROR_SUCCESS ? info.viewGdiDeviceName : L"";
}

static bool isVirtual(const Path& path) {
    return targetId(path).find(L"#mtt1337#") != std::wstring::npos;
}

static bool remoteSession() {
    LPWSTR buffer = nullptr;
    DWORD count = 0;
    bool remote = GetSystemMetrics(SM_REMOTESESSION) != 0;
    if (WTSQuerySessionInformationW(WTS_CURRENT_SERVER_HANDLE, WTS_CURRENT_SESSION,
                                    WTSClientProtocolType, &buffer, &count)) {
        if (count == sizeof(USHORT)) remote = *reinterpret_cast<USHORT*>(buffer) != 0;
        WTSFreeMemory(buffer);
    }
    return remote;
}

static LONG setLayout(Layout& state, UINT32 flags) {
    return SetDisplayConfig(static_cast<UINT32>(state.paths.size()), state.paths.data(),
                            static_cast<UINT32>(state.modes.size()), state.modes.empty() ? nullptr : state.modes.data(),
                            SDC_USE_SUPPLIED_DISPLAY_CONFIG | flags);
}

static LONG apply(Layout& state, UINT32 additionalFlags = 0) {
    return setLayout(state, SDC_APPLY | additionalFlags);
}

class Restore {
public:
    Layout snap;
    bool armed = false;
    ~Restore() {
        if (!armed) return;
        LONG rc = apply(snap);
        if (rc != ERROR_SUCCESS) rc = apply(snap, SDC_ALLOW_CHANGES);
        if (rc != ERROR_SUCCESS) {
            // No Pulse change is saved to the display database. Fall back to the user's saved topology.
            rc = SetDisplayConfig(0, nullptr, 0, nullptr, SDC_APPLY | SDC_USE_DATABASE_CURRENT);
            if (rc != ERROR_SUCCESS) std::cerr << "No se pudo recuperar la topologia anterior: " << rc << std::endl;
        }
    }
};

static DEVMODEW current(const std::wstring& name) {
    DEVMODEW mode{};
    mode.dmSize = sizeof(mode);
    if (!EnumDisplaySettingsW(name.c_str(), ENUM_CURRENT_SETTINGS, &mode))
        throw std::runtime_error("Windows no ha publicado un modo activo para la pantalla seleccionada.");
    return mode;
}

static std::wstring primaryName() {
    POINT origin{};
    HMONITOR handle = MonitorFromPoint(origin, MONITOR_DEFAULTTOPRIMARY);
    MONITORINFOEXW info{};
    info.cbSize = sizeof(info);
    if (!GetMonitorInfoW(handle, &info)) throw std::runtime_error("Esta sesion no tiene un escritorio interactivo activo.");
    return info.szDevice;
}

// Let CCD compute target timings from a complete desktop surface and a legal refresh request.
// With an unspecified refresh Windows rejects a retained progressive scan-line ordering (87).
static Layout virtualOnly(Path p, DWORD width, DWORD height) {
    p.flags = DISPLAYCONFIG_PATH_ACTIVE;
    p.sourceInfo.modeInfoIdx = 0;
    p.targetInfo.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
    p.targetInfo.refreshRate = {60, 1};
    p.targetInfo.scanLineOrdering = DISPLAYCONFIG_SCANLINE_ORDERING_PROGRESSIVE;
    p.targetInfo.scaling = DISPLAYCONFIG_SCALING_IDENTITY;
    Mode source{};
    source.infoType = DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE;
    source.adapterId = p.sourceInfo.adapterId;
    source.id = p.sourceInfo.id;
    source.sourceMode = {width, height, DISPLAYCONFIG_PIXELFORMAT_32BPP, {0, 0}};
    return {{p}, {source}};
}

// Preserve the other monitors' timings and relative placement if the driver needs an extended desktop.
static Layout virtualPrimary(const Layout& snapshot, Layout single) {
    const LONG width = static_cast<LONG>(single.modes[0].sourceMode.width);
    LONG minX = LONG_MAX;
    for (const auto& p : snapshot.paths) {
        if (!isVirtual(p) && p.sourceInfo.modeInfoIdx < snapshot.modes.size())
            minX = (std::min)(minX, snapshot.modes[p.sourceInfo.modeInfoIdx].sourceMode.position.x);
    }
    if (minX == LONG_MAX) return single;
    std::vector<UINT32> copied(snapshot.modes.size(), DISPLAYCONFIG_PATH_MODE_IDX_INVALID);
    auto copy = [&](UINT32 old) -> UINT32 {
        if (old >= snapshot.modes.size()) return DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        if (copied[old] == DISPLAYCONFIG_PATH_MODE_IDX_INVALID) {
            auto mode = snapshot.modes[old];
            if (mode.infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
                mode.sourceMode.position.x += width - minX;
            copied[old] = static_cast<UINT32>(single.modes.size());
            single.modes.push_back(mode);
        }
        return copied[old];
    };
    for (auto p : snapshot.paths) {
        if (isVirtual(p)) continue;
        p.sourceInfo.modeInfoIdx = copy(p.sourceInfo.modeInfoIdx);
        p.targetInfo.modeInfoIdx = copy(p.targetInfo.modeInfoIdx);
        single.paths.push_back(p);
    }
    return single;
}

static std::wstring waitForVirtual(const std::wstring& target, DWORD width, DWORD height, bool sole) {
    for (int i = 0; i < 40; ++i) {
        auto live = getLayout(QDC_ONLY_ACTIVE_PATHS);
        if (!sole || live.paths.size() == 1) {
            for (const auto& p : live.paths) {
                if (targetId(p) != target) continue;
                auto name = sourceName(p);
                DEVMODEW dm{};
                dm.dmSize = sizeof(dm);
                if (!name.empty() && EnumDisplaySettingsW(name.c_str(), ENUM_CURRENT_SETTINGS, &dm)
                    && dm.dmPelsWidth == width && dm.dmPelsHeight == height && dm.dmDisplayFrequency == 60
                    && dm.dmPosition.x == 0 && dm.dmPosition.y == 0 && primaryName() == name)
                    return name;
            }
        }
        Sleep(100);
    }
    return L"";
}

static std::wstring activateVirtual(Restore& restore, DWORD width, DWORD height) {
    restore.snap = getLayout(QDC_ONLY_ACTIVE_PATHS);
    Layout all = getLayout(QDC_ALL_PATHS);
    std::vector<Path> candidates;
    for (const Path& p : all.paths)
        if (p.targetInfo.targetAvailable && isVirtual(p)) candidates.push_back(p);
    if (candidates.empty())
        throw std::runtime_error("No hay un monitor Virtual Display Driver MTT1337 disponible en la consola. Instala o activa el VDD de Pulse; tambien puedes usar el perfil desktop.");
    // Prefer the currently attached path. Some GPUs expose multiple possible routes to one target.
    std::stable_sort(candidates.begin(), candidates.end(), [](const Path& a, const Path& b) {
        return !!(a.flags & DISPLAYCONFIG_PATH_ACTIVE) > !!(b.flags & DISPLAYCONFIG_PATH_ACTIVE);
    });
    if (restore.snap.paths.size() == 1 && isVirtual(restore.snap.paths.front())) {
        auto name = sourceName(restore.snap.paths.front());
        auto before = current(name);
        if (before.dmPelsWidth == width && before.dmPelsHeight == height && before.dmDisplayFrequency == 60) return name;
    }
    LONG lastError = ERROR_BAD_CONFIGURATION;
    for (bool extend : {false, true}) {
        for (const auto& candidate : candidates) {
            const auto id = targetId(candidate);
            auto state = virtualOnly(candidate, width, height);
            if (extend) {
                state = virtualPrimary(restore.snap, std::move(state));
                if (state.paths.size() == 1) continue;
            }
            for (UINT32 adjust : {0u, static_cast<UINT32>(SDC_ALLOW_CHANGES)}) {
                lastError = setLayout(state, SDC_VALIDATE | adjust);
                if (lastError != ERROR_SUCCESS) continue;
                lastError = apply(state, adjust);
                if (lastError != ERROR_SUCCESS) continue;
                restore.armed = true;
                auto name = waitForVirtual(id, width, height, !extend);
                if (!name.empty()) return name;
                lastError = ERROR_BAD_CONFIGURATION;
            }
        }
    }
    throw std::runtime_error("El monitor MTT1337 no activo " + std::to_string(width) + "x"
        + std::to_string(height) + " a 60 Hz en consola (CCD " + std::to_string(lastError) + ").");
}

struct DxgiOutput { int adapter = -1, index = -1; RECT rect{}; std::wstring adapterName; };
static DxgiOutput dxgiOutput(const std::wstring& name) {
    ComPtr<IDXGIFactory1> factory;
    if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return {};
    for (UINT a = 0; ; ++a) {
        ComPtr<IDXGIAdapter1> adapter;
        if (FAILED(factory->EnumAdapters1(a, &adapter))) break;
        for (UINT i = 0; ; ++i) {
            ComPtr<IDXGIOutput> output;
            if (FAILED(adapter->EnumOutputs(i, &output))) break;
            DXGI_OUTPUT_DESC desc{};
            if (SUCCEEDED(output->GetDesc(&desc)) && desc.AttachedToDesktop && name == desc.DeviceName) {
                DXGI_ADAPTER_DESC1 gpu{};
                adapter->GetDesc1(&gpu);
                return {static_cast<int>(a), static_cast<int>(i), desc.DesktopCoordinates, gpu.Description};
            }
        }
    }
    return {};
}

static std::wstring quotedJson(const std::wstring& value) {
    std::wostringstream out;
    out << L'"';
    for (wchar_t c : value) {
        if (c == L'"' || c == L'\\') out << L'\\' << c;
        else if (c < 32 || c > 126) out << L"\\u" << std::hex << std::setw(4) << std::setfill(L'0') << static_cast<unsigned>(c);
        else out << c;
    }
    out << L'"';
    return out.str();
}

int wmain(int argc, wchar_t** argv) {
    try {
        if (argc != 2) throw std::runtime_error("Se necesita un perfil de pantalla.");
        std::wstring profile = argv[1];
        const bool probe = profile == L"probe-retina" || profile == L"probe-desktop";
        if (!probe && profile != L"retina" && profile != L"panel" && profile != L"4k" && profile != L"desktop")
            throw std::runtime_error("Perfil de pantalla desconocido.");
        SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        const bool remote = remoteSession();
        Restore restore;
        const bool requestVirtual = profile != L"desktop" && profile != L"probe-desktop" && !remote;
        std::wstring name = requestVirtual && !probe
            ? activateVirtual(restore, profile == L"4k" ? 3840 : 2560,
                              profile == L"4k" ? 2160 : (profile == L"panel" ? 1664 : 1600))
            : primaryName();
        std::wstring target;
        bool isVdd = false;
        size_t activePaths = 0;
        if (!remote) {
            auto live = getLayout(QDC_ONLY_ACTIVE_PATHS);
            activePaths = live.paths.size();
            for (const auto& p : live.paths) {
                if (probe && requestVirtual ? isVirtual(p) : sourceName(p) == name) {
                    name = sourceName(p);
                    target = targetId(p);
                    isVdd = isVirtual(p);
                    break;
                }
            }
            if (requestVirtual && !isVdd) throw std::runtime_error("El monitor MTT1337 no esta activo.");
        }
        if (target.empty()) target = L"gdi:" + name;
        auto mode = current(name);
        DxgiOutput out{};
        for (int n = 0; n < 15 && out.adapter < 0; ++n) {
            out = dxgiOutput(name);
            if (out.adapter < 0) Sleep(100);
        }
        std::wcout << L"{\"x\":" << mode.dmPosition.x << L",\"y\":" << mode.dmPosition.y
            << L",\"width\":" << mode.dmPelsWidth << L",\"height\":" << mode.dmPelsHeight
            << L",\"refresh\":" << mode.dmDisplayFrequency << L",\"adapter\":" << out.adapter
            << L",\"output\":" << out.index << L",\"rdp\":" << (remote ? L"true" : L"false")
            << L",\"virtual_display\":" << (isVdd ? L"true" : L"false")
            << L",\"device_name\":" << quotedJson(name) << L",\"target_id\":" << quotedJson(target)
            << L",\"adapter_name\":" << quotedJson(out.adapterName)
            << L",\"active_paths\":" << activePaths << L"}" << std::endl;
        if (probe) return 0;
        // The OS closes the pipe when the host disappears, including on a crash.
        std::string line;
        std::getline(std::cin, line);
        return 0;
    } catch (const std::exception& e) {
        std::cerr << e.what() << std::endl;
        return 1;
    }
}
