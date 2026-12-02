// One authenticated streaming session owns this process through a private stdin pipe.
// Core Audio endpoint IDs are stable across processes; device indices and translated
// friendly names are not. Only render defaults are changed. No capture role is changed.
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <roapi.h>
#include <wrl/client.h>
#include <wrl/wrappers/corewrappers.h>
#include <mmdeviceapi.h>
#include <audiopolicy.h>
#include <endpointvolume.h>
#include <functiondiscoverykeys_devpkey.h>
#include <tlhelp32.h>
#include <shlobj.h>
#include <wintrust.h>
#include <softpub.h>
#include <wincrypt.h>
#include <array>
#include <algorithm>
#include <cstdio>
#include <cwctype>
#include <iomanip>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Wrappers::HStringReference;
using Roles = std::array<std::wstring, 3>;
constexpr std::array<ERole, 3> roles{eConsole, eMultimedia, eCommunications};

static std::string hexError(HRESULT hr) {
    char hex[16];
    sprintf_s(hex, "0x%08lX", static_cast<unsigned long>(hr));
    return hex;
}
static void check(HRESULT hr, const char* where) {
    if (FAILED(hr)) throw std::runtime_error(std::string(where) + " (" + hexError(hr) + ")");
}
static std::string utf8(const std::wstring& s) {
    if (s.empty()) return {};
    int n = WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0, nullptr, nullptr);
    if (!n) throw std::runtime_error("A Windows audio device name could not be encoded.");
    std::string out(n, 0);
    WideCharToMultiByte(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), n, nullptr, nullptr);
    return out;
}
static std::string quote(const std::string& s) {
    std::ostringstream out;
    out << '"';
    for (unsigned char c : s) {
        if (c == '"' || c == '\\') out << '\\' << static_cast<char>(c);
        else if (c < 32) out << "\\u" << std::hex << std::setw(4) << std::setfill('0') << +c << std::dec;
        else out << static_cast<char>(c);
    }
    out << '"';
    return out.str();
}
static std::string q(const std::wstring& s) { return quote(utf8(s)); }
static std::wstring lower(std::wstring s) {
    for (auto& ch : s) ch = static_cast<wchar_t>(towlower(ch));
    return s;
}
static std::wstring idOf(IMMDevice* device) {
    LPWSTR raw = nullptr;
    check(device->GetId(&raw), "Read audio endpoint identity");
    std::wstring id(raw);
    CoTaskMemFree(raw);
    return id;
}
static std::wstring property(IPropertyStore* props, REFPROPERTYKEY key) {
    PROPVARIANT value{};
    std::wstring text;
    if (SUCCEEDED(props->GetValue(key, &value)) && value.vt == VT_LPWSTR && value.pwszVal) text = value.pwszVal;
    PropVariantClear(&value);
    return text;
}
static std::wstring defaultId(IMMDeviceEnumerator* devices, ERole role) {
    ComPtr<IMMDevice> dev;
    check(devices->GetDefaultAudioEndpoint(eRender, role, &dev), "Read current Windows playback default");
    return idOf(dev.Get());
}
static Roles defaults(IMMDeviceEnumerator* devices) {
    Roles result;
    for (auto r : roles) result[r] = defaultId(devices, r);
    return result;
}
static std::string rolesJson(const Roles& ids) {
    return "{\"console\":" + q(ids[eConsole]) + ",\"multimedia\":" + q(ids[eMultimedia]) +
        ",\"communications\":" + q(ids[eCommunications]) + "}";
}

struct Render {
    ComPtr<IMMDevice> dev;
    std::wstring id, name, adapter;
    std::string family;
};
static std::vector<Render> renders(IMMDeviceEnumerator* devices) {
    ComPtr<IMMDeviceCollection> collection;
    check(devices->EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, &collection), "Enumerate active render endpoints");
    UINT count;
    check(collection->GetCount(&count), "Count active render endpoints");
    std::vector<Render> result;
    for (UINT i = 0; i < count; ++i) {
        Render r;
        ComPtr<IPropertyStore> props;
        if (FAILED(collection->Item(i, &r.dev)) || FAILED(r.dev->OpenPropertyStore(STGM_READ, &props))) continue;
        r.id = idOf(r.dev.Get());
        r.name = property(props.Get(), PKEY_Device_FriendlyName);
        r.adapter = property(props.Get(), PKEY_DeviceInterface_FriendlyName);
        const auto adapter = lower(r.adapter);
        // Match the installed driver identity, never a substring of a user's speaker name.
        if (adapter == L"steam streaming speakers") r.family = "steam";
        else if (adapter == L"vb-audio virtual cable" || adapter == L"vb-audio cable") r.family = "vb-cable";
        result.push_back(std::move(r));
    }
    return result;
}
static const Render* candidate(const std::vector<Render>& all) {
    for (const char* family : {"steam", "vb-cable"}) {
        const Render* selected = nullptr;
        for (const auto& r : all) {
            if (r.family != family) continue;
            if (selected) {selected = nullptr; break;}  // Multiple matching endpoints are ambiguous.
            selected = &r;
        }
        if (selected) return selected;
    }
    return nullptr;
}
template<class T> static ComPtr<T> activate(IMMDevice* d) {
    ComPtr<T> obj;
    d->Activate(__uuidof(T), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(obj.GetAddressOf()));
    return obj;
}
static float level(IAudioMeterInformation* meter) {
    float value;
    return meter && SUCCEEDED(meter->GetPeakValue(&value)) ? value : -1.f;
}
static std::string levelJson(float peak) { return peak < 0 ? "null" : std::to_string(peak); }
static std::wstring imageName(DWORD pid) {
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!process) return {};
    wchar_t raw[32768];
    DWORD n = static_cast<DWORD>(std::size(raw));
    BOOL ok = QueryFullProcessImageNameW(process, 0, raw, &n);
    CloseHandle(process);
    if (!ok) return {};
    std::wstring path(raw, n);
    return path.substr(path.find_last_of(L"\\/") + 1);
}
static bool browser(const std::wstring& image) {
    static const std::array<std::wstring, 9> known{L"brave.exe", L"chrome.exe", L"msedge.exe",
        L"firefox.exe", L"opera.exe", L"vivaldi.exe", L"chromium.exe", L"waterfox.exe", L"librewolf.exe"};
    return std::find(known.begin(), known.end(), lower(image)) != known.end();
}

// The per-application routing preference is read-only here. The WinRT factory IID
// changed in Windows 10 21H2; both ABIs put GetPersistedDefaultAudioEndpoint at
// IInspectable + 19 volume/chat methods + SetPersistedDefaultAudioEndpoint.
class AppPreferences {
    ComPtr<IInspectable> factory;
public:
    AppPreferences() {
        HStringReference name(L"Windows.Media.Internal.AudioPolicyConfig");
        for (const auto id : {L"{AB3D4648-E242-459F-B02F-541C70306324}", L"{2A59116D-6C4F-45E0-A74F-707E3FEF9258}"}) {
            IID iid{};
            CLSIDFromString(id, &iid);
            if (SUCCEEDED(RoGetActivationFactory(name.Get(), iid, reinterpret_cast<void**>(factory.GetAddressOf())))) break;
        }
    }
    HRESULT get(DWORD pid, ERole role, std::wstring& output) const {
        if (!factory) return E_NOINTERFACE;
        using Fn = HRESULT(STDMETHODCALLTYPE*)(IInspectable*, UINT32, EDataFlow, ERole, HSTRING*);
        auto fn = reinterpret_cast<Fn>((*reinterpret_cast<void***>(factory.Get()))[6 + 19 + 1]);
        HSTRING value = nullptr;
        HRESULT hr = fn(factory.Get(), pid, eRender, role, &value);
        if (SUCCEEDED(hr) && value) {
            UINT32 len;
            const wchar_t* str = WindowsGetStringRawBuffer(value, &len);
            output.assign(str, len);
        }
        WindowsDeleteString(value);
        return hr;
    }
};
struct Session {
    DWORD pid;
    AudioSessionState state;
    std::wstring image;
    float peak;
};
static std::vector<Session> sessions(IMMDevice* dev) {
    std::vector<Session> result;
    auto manager = activate<IAudioSessionManager2>(dev);
    ComPtr<IAudioSessionEnumerator> list;
    if (!manager || FAILED(manager->GetSessionEnumerator(&list))) return result;
    int count = 0;
    list->GetCount(&count);
    for (int i = 0; i < count; ++i) {
        ComPtr<IAudioSessionControl> control;
        ComPtr<IAudioSessionControl2> extended;
        if (FAILED(list->GetSession(i, &control)) || FAILED(control.As(&extended))) continue;
        Session s{};
        if (FAILED(extended->GetProcessId(&s.pid)) || FAILED(control->GetState(&s.state))) continue;
        s.image = imageName(s.pid);
        ComPtr<IAudioMeterInformation> meter;
        control.As(&meter);
        s.peak = level(meter.Get());
        result.push_back(std::move(s));
    }
    return result;
}

// A browser can keep playing on a device explicitly selected inside the browser.
// A zero-level, inactive or recently migrating old session is not a routing failure.
static bool browserPlayingElsewhere(const std::vector<Render>& all, const Render& target) {
    for (const auto& r : all) {
        if (r.id == target.id) continue;
        auto meter = activate<IAudioMeterInformation>(r.dev.Get());
        if (level(meter.Get()) == 0.f) continue;
        for (const auto& s : sessions(r.dev.Get())) {
            if (s.state == AudioSessionStateActive && browser(s.image) && s.peak > 0.001f) return true;
        }
    }
    return false;
}
static std::string preferenceJson(const AppPreferences& prefs, DWORD pid) {
    std::ostringstream out;
    out << "[";
    for (auto r : roles) {
        if (r != eConsole) out << ",";
        std::wstring value;
        HRESULT hr = prefs.get(pid, r, value);
        out << "{\"hr\":" << quote(hexError(hr)) << ",\"device\":" << (value.empty() ? "null" : q(value)) << "}";
    }
    out << "]";
    return out.str();
}

static bool mixerRunning() {
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) throw std::runtime_error("Could not inspect the audio mixer.");
    PROCESSENTRY32W item{sizeof(item)};
    bool found = false;
    DWORD self = 0;
    ProcessIdToSessionId(GetCurrentProcessId(), &self);
    for (BOOL ok = Process32FirstW(snap, &item); ok; ok = Process32NextW(snap, &item)) {
        const auto name = lower(item.szExeFile);
        if (name != L"voicemeeter.exe" && name != L"voicemeeterpro.exe" && name != L"voicemeeter8.exe" &&
            name != L"voicemeeterx64.exe" && name != L"voicemeeterprox64.exe" && name != L"voicemeeter8x64.exe") continue;
        DWORD session = 0;
        if (ProcessIdToSessionId(item.th32ProcessID, &session) && session == self) {found = true; break;}
    }
    CloseHandle(snap);
    return found;
}
static bool vendorSignature(const std::wstring& file, HANDLE lockedFile) {
    WINTRUST_FILE_INFO info{};
    info.cbStruct = sizeof(info);
    info.pcwszFilePath = file.c_str();
    info.hFile = lockedFile;
    WINTRUST_DATA trust{};
    trust.cbStruct = sizeof(trust);
    trust.dwUIChoice = WTD_UI_NONE;
    trust.dwUnionChoice = WTD_CHOICE_FILE;
    trust.pFile = &info;
    trust.dwStateAction = WTD_STATEACTION_VERIFY;
    trust.dwProvFlags = WTD_CACHE_ONLY_URL_RETRIEVAL;
    GUID action = WINTRUST_ACTION_GENERIC_VERIFY_V2;
    LONG status = WinVerifyTrust(nullptr, &action, &trust);
    bool vendor = false;
    if (status == ERROR_SUCCESS) {
        auto* data = WTHelperProvDataFromStateData(trust.hWVTStateData);
        auto* signer = data ? WTHelperGetProvSignerFromChain(data, 0, FALSE, 0) : nullptr;
        if (signer && signer->csCertChain && signer->pasCertChain[0].pCert) {
            wchar_t org[256]{};
            CertGetNameStringW(signer->pasCertChain[0].pCert, CERT_NAME_ATTR_TYPE, 0,
                const_cast<char*>(szOID_ORGANIZATION_NAME), org, static_cast<DWORD>(std::size(org)));
            const auto name = lower(org);
            vendor = name == L"burel vincent entrepreneur individuel" || name == L"burel vincent" || name == L"vb-audio software";
        }
    }
    trust.dwStateAction = WTD_STATEACTION_CLOSE;
    WinVerifyTrust(nullptr, &action, &trust);
    return vendor;
}
static HMODULE installedMixerLibrary() {
    for (const auto* folder : {&FOLDERID_ProgramFilesX86, &FOLDERID_ProgramFilesX64}) {
        PWSTR path = nullptr;
        if (FAILED(SHGetKnownFolderPath(*folder, KF_FLAG_DEFAULT, nullptr, &path))) continue;
        std::wstring dll = std::wstring(path) + L"\\VB\\Voicemeeter\\VoicemeeterRemote64.dll";
        CoTaskMemFree(path);
        HANDLE locked = CreateFileW(dll.c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING,
            FILE_ATTRIBUTE_NORMAL, nullptr);
        if (locked == INVALID_HANDLE_VALUE) continue;
        HMODULE library = nullptr;
        if (vendorSignature(dll, locked)) {
            library = LoadLibraryExW(dll.c_str(), nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32 | LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR);
        }
        CloseHandle(locked);
        if (library) return library;
    }
    throw std::runtime_error("Voicemeeter is running but its signed, installed VB-Audio Remote API could not be opened. Close Voicemeeter or repair its installation.");
}

// Live hardware monitoring (e.g. microphone -> A1) bypasses the default Windows
// playback route. The remote API changes only an assigned hardware bus's Mute bit.
// Strips, virtual B buses, capture devices, volume and the mixer engine stay intact.
class MixerGuard {
    struct Bus {
        std::string key;
        std::wstring device;
        bool before;
        bool ours = false;
    };
    using Login = LONG(WINAPI*)();
    using MixerType = LONG(WINAPI*)(LONG*);
    using ReadFloat = LONG(WINAPI*)(const char*, float*);
    using WriteFloat = LONG(WINAPI*)(const char*, float);
    using ReadString = LONG(WINAPI*)(const char*, wchar_t*);
    HMODULE library = nullptr;
    Login logout = nullptr, refresh = nullptr;
    ReadString getText = nullptr;
    ReadFloat getValue = nullptr;
    WriteFloat setValue = nullptr;
    std::vector<Bus> buses;
    bool logged = false;
    LONG type = 0;

    template<typename Fn> Fn symbol(const char* name) {
        auto symbol = GetProcAddress(library, name);
        if (!symbol) throw std::runtime_error(std::string("The installed Voicemeeter API lacks ") + name + ".");
        // FARPROC and these vendor-declared C functions share the x64 calling convention.
        Fn ptr;
        static_assert(sizeof(ptr) == sizeof(symbol));
        memcpy(&ptr, &symbol, sizeof(ptr));
        return ptr;
    }
    std::wstring device(const std::string& key) {
        wchar_t value[512]{};
        if (getText((key + ".device.name").c_str(), value) != 0) throw std::runtime_error("Could not read the Voicemeeter hardware output device.");
        return value;
    }
    bool muted(const Bus& bus) {
        float value = 0;
        if (getValue((bus.key + ".Mute").c_str(), &value) != 0) throw std::runtime_error("Could not read the Voicemeeter hardware monitor mute state.");
        return value >= .5f;
    }
    void setMute(const Bus& bus, bool mute) {
        if (setValue((bus.key + ".Mute").c_str(), mute ? 1.f : 0.f) != 0) throw std::runtime_error("Could not change the Voicemeeter hardware monitor mute state.");
        for (int i = 0; i < 30; ++i) {
            Sleep(20);
            if (refresh() >= 0 && muted(bus) == mute) return;
        }
        throw std::runtime_error("Voicemeeter did not confirm its hardware monitor mute state.");
    }
public:
    void inspect(const std::vector<Render>& all) {
        if (!mixerRunning()) return;
        library = installedMixerLibrary();
        auto login = symbol<Login>("VBVMR_Login");
        logout = symbol<Login>("VBVMR_Logout");
        refresh = symbol<Login>("VBVMR_IsParametersDirty");
        getText = symbol<ReadString>("VBVMR_GetParameterStringW");
        getValue = symbol<ReadFloat>("VBVMR_GetParameterFloat");
        setValue = symbol<WriteFloat>("VBVMR_SetParameterFloat");
        auto getType = symbol<MixerType>("VBVMR_GetVoicemeeterType");
        auto rc = login();
        logged = rc >= 0;
        if (rc != 0) throw std::runtime_error("Voicemeeter is running but its hardware monitor cannot be reached.");
        for (int i = 0; i < 30; ++i) {
            if (refresh() >= 0 && getType(&type) == 0 && type >= 1 && type <= 3) break;
            Sleep(20);
        }
        if (type < 1 || type > 3) throw std::runtime_error("The Voicemeeter hardware monitor layout is unavailable.");
        int count = type == 1 ? 1 : (type == 2 ? 3 : 5);
        for (int i = 0; i < count; ++i) {
            Bus bus{"Bus[" + std::to_string(i) + "]", {}, false};
            bus.device = device(bus.key);
            if (bus.device.empty()) continue;
            // Compare the actual configured A bus destination to Core Audio's full
            // name, never a substring that might select a capture or loopback bus.
            const auto name = lower(bus.device);
            auto found = std::find_if(all.begin(), all.end(), [&](const Render& r) { return lower(r.name) == name; });
            if (found == all.end()) throw std::runtime_error("Voicemeeter uses an unrecognized hardware output. Disable its hardware monitoring before streaming.");
            const auto adapter = lower(found->adapter);
            if (!found->family.empty() || adapter.find(L"voicemeeter") != std::wstring::npos ||
                adapter.find(L"vb-audio") != std::wstring::npos || adapter.find(L"steam streaming") != std::wstring::npos) continue;
            bus.before = muted(bus);
            buses.push_back(std::move(bus));
        }
    }
    void start() {
        for (auto& bus : buses) {
            if (bus.before) continue;
            bus.ours = true;
            setMute(bus, true);
        }
    }
    std::string json() const {
        std::ostringstream out;
        out << "{\"type\":" << type << ",\"hardware_buses\":[";
        bool first = true;
        for (const auto& b : buses) {
            if (!first) out << ",";
            first = false;
            out << "{\"bus\":" << quote(b.key) << ",\"device\":" << q(b.device) << ",\"initial_muted\":"
                << (b.before ? "true" : "false") << "}";
        }
        out << "]}";
        return out.str();
    }
    void verify() {
        if (buses.empty()) return;
        if (refresh() < 0) throw std::runtime_error("Voicemeeter hardware monitoring became unavailable.");
        for (const auto& bus : buses) {
            if (device(bus.key) != bus.device || !muted(bus)) {
                throw std::runtime_error("Voicemeeter hardware monitoring changed. Reconnect Echo to route desktop audio again.");
            }
        }
    }
    bool restore() noexcept {
        bool ok = true;
        for (auto& bus : buses) {
            if (!bus.ours) continue;
            try {
                if (refresh() < 0) throw std::runtime_error("Voicemeeter is unavailable.");
                if (device(bus.key) == bus.device && muted(bus)) setMute(bus, false);
                bus.ours = false;
            } catch (...) { ok = false; }
        }
        return ok;
    }
    ~MixerGuard() {
        restore();
        if (logged) logout();
        if (library) FreeLibrary(library);
    }
};
static void probe(IMMDeviceEnumerator* devices, const std::vector<Render>& all) {
    AppPreferences prefs;
    const auto* target = candidate(all);
    std::ostringstream out;
    MixerGuard mixer;
    std::string state;
    try { mixer.inspect(all); state = mixer.json(); }
    catch (const std::exception& e) { state = "{\"error\":" + quote(e.what()) + "}"; }
    out << "{\"ok\":true,\"mixer\":" << state << ",\"defaults\":" << rolesJson(defaults(devices)) << ",\"candidate\":"
        << (target ? q(target->id) : "null") << ",\"renders\":[";
    bool first = true;
    for (const auto& r : all) {
        if (!first) out << ",";
        first = false;
        auto meter = activate<IAudioMeterInformation>(r.dev.Get());
        auto volume = activate<IAudioEndpointVolume>(r.dev.Get());
        BOOL muted;
        std::string mute = volume && SUCCEEDED(volume->GetMute(&muted)) ? (muted ? "true" : "false") : "null";
        out << "{\"id\":" << q(r.id) << ",\"name\":" << q(r.name) << ",\"adapter\":" << q(r.adapter)
            << ",\"family\":" << quote(r.family) << ",\"muted\":" << mute << ",\"peak\":" << levelJson(level(meter.Get())) << ",\"sessions\":[";
        bool firstSession = true;
        for (const auto& s : sessions(r.dev.Get())) {
            if (!firstSession) out << ",";
            firstSession = false;
            out << "{\"pid\":" << s.pid << ",\"image\":" << q(s.image) << ",\"state\":" << s.state << ",\"peak\":" << levelJson(s.peak);
            if (browser(s.image)) out << ",\"render_preferences\":" << preferenceJson(prefs, s.pid);
            out << "}";
        }
        out << "]}";
    }
    out << "]}";
    std::cout << out.str() << std::endl;
}

class Router {
    ComPtr<IUnknown> policy;
    ComPtr<IMMDeviceEnumerator> devices;
    std::wstring sink;
    Roles saved;
    bool armed = false;

    HRESULT set(const std::wstring& id, ERole role) {
        // IPolicyConfig (Win7/Win10 RS1 onward) has 10 methods before SetDefaultEndpoint.
        using Fn = HRESULT(STDMETHODCALLTYPE*)(IUnknown*, LPCWSTR, ERole);
        auto fn = reinterpret_cast<Fn>((*reinterpret_cast<void***>(policy.Get()))[3 + 10]);
        return fn(policy.Get(), id.c_str(), role);
    }
public:
    Router(IMMDeviceEnumerator* enumerator, const Render& target) : devices(enumerator), sink(target.id), saved(defaults(enumerator)) {
        CLSID cls{}, iid{};
        CLSIDFromString(L"{870AF99C-171D-4F9E-AF0D-E63DF40C2BC9}", &cls);
        CLSIDFromString(L"{F8679F50-850A-41CF-9C72-430F290290C8}", &iid);
        check(CoCreateInstance(cls, nullptr, CLSCTX_ALL, iid, reinterpret_cast<void**>(policy.GetAddressOf())), "Open Windows playback routing");
    }
    void start() {
        armed = true;
        for (auto r : roles) {
            if (defaultId(devices.Get(), r) != sink) check(set(sink, r), "Set remote playback endpoint");
        }
        for (const auto& id : defaults(devices.Get())) {
            if (id != sink) throw std::runtime_error("Windows did not select the remote playback endpoint.");
        }
    }
    bool restore() noexcept {
        if (!armed) return true;
        std::array<bool, 3> restoreRole{};
        bool ok = true;
        for (auto r : roles) {
            try { restoreRole[r] = defaultId(devices.Get(), r) == sink && saved[r] != sink; }
            catch (...) { ok = false; }
        }
        for (auto r : roles) {
            if (restoreRole[r] && FAILED(set(saved[r], r))) ok = false;
        }
        for (auto r : roles) {
            if (!restoreRole[r]) continue;
            try { if (defaultId(devices.Get(), r) != saved[r]) ok = false; }
            catch (...) { ok = false; }
        }
        armed = false;
        return ok;
    }
    ~Router() { restore(); }
};
static void waitForHost(HANDLE input, IMMDeviceEnumerator* devices,
                        const std::vector<Render>& all, const Render& target, MixerGuard& mixer) {
    DWORD ticks = 0, wrongOutput = 0;
    while (std::cout.good()) {
        DWORD available = 0;
        if (!PeekNamedPipe(input, nullptr, 0, nullptr, &available, nullptr)) {
            const auto err = GetLastError();
            if (err == ERROR_BROKEN_PIPE || err == ERROR_PIPE_NOT_CONNECTED) return;
            check(HRESULT_FROM_WIN32(err), "Monitor audio host control pipe");
        }
        if (available) {
            char discard[64];
            DWORD n;
            if (!ReadFile(input, discard, (std::min)(available, static_cast<DWORD>(sizeof(discard))), &n, nullptr) || !n) return;
        }
        Sleep(200);
        if (++ticks % 5 != 0) continue;
        mixer.verify();
        for (const auto& id : defaults(devices)) {
            if (id != target.id) throw std::runtime_error("The Windows playback device changed. Reconnect Echo to route audio again.");
        }
        if (ticks < 15) continue;
        wrongOutput = browserPlayingElsewhere(all, target) ? wrongOutput + 1 : 0;
        if (wrongOutput >= 3) {
            throw std::runtime_error("The browser is still playing on another device. Select Default in its audio settings and Windows Volume mixer, then reconnect Echo.");
        }
    }
}
static void route(IMMDeviceEnumerator* devices, const std::vector<Render>& all) {
    HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
    if (!input || GetFileType(input) != FILE_TYPE_PIPE) throw std::runtime_error("Desktop audio needs a host-owned control pipe.");
    const auto* target = candidate(all);
    if (!target) throw std::runtime_error("Desktop audio needs Steam Streaming Speakers or a separate VB-CABLE playback device.");
    AppPreferences prefs;
    for (const auto& r : all) {
        for (const auto& s : sessions(r.dev.Get())) {
            if (!browser(s.image) || s.state == AudioSessionStateExpired) continue;
            for (auto role : {eConsole, eMultimedia}) {
                std::wstring preferred;
                if (SUCCEEDED(prefs.get(s.pid, role, preferred)) && !preferred.empty() && lower(preferred).find(lower(target->id)) == std::wstring::npos) {
                    throw std::runtime_error("In Windows Settings > System > Sound > Volume mixer, set " + utf8(s.image) +
                        " output to Default, then reconnect Echo.");
                }
            }
        }
    }
    Router routing(devices, *target);
    MixerGuard mixer;
    mixer.inspect(all);
    try {
        mixer.start();
        routing.start();
        std::cout << "{\"ok\":true,\"endpoint_id\":" << q(target->id) << ",\"endpoint_name\":" << q(target->name)
                  << ",\"adapter_name\":" << q(target->adapter) << ",\"family\":" << quote(target->family) << "}" << std::endl;
        waitForHost(input, devices, all, *target, mixer);
    } catch (const std::exception& err) {
        bool rolesRestored = routing.restore();
        bool monitorRestored = mixer.restore();
        if (!rolesRestored || !monitorRestored) {
            throw std::runtime_error(std::string(err.what()) + " Windows could not restore every prior playback or hardware monitoring setting.");
        }
        throw;
    }
    bool restored = routing.restore();
    bool restoredMonitor = mixer.restore();
    if (!restored || !restoredMonitor) throw std::runtime_error("Windows could not restore every prior playback or hardware monitoring setting.");
    std::cout << "{\"ok\":true,\"restored\":true}" << std::endl;
}

int wmain(int argc, wchar_t** argv) {
    if (argc != 2 && argc != 3) return 2;
    HRESULT hr = RoInitialize(RO_INIT_MULTITHREADED);
    if (FAILED(hr)) return 1;
    int rc = 0;
    HANDLE mutex = nullptr;
    try {
        ComPtr<IMMDeviceEnumerator> devices;
        check(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&devices)), "Open Windows audio devices");
        auto all = renders(devices.Get());
        if (argc == 2 && wcscmp(argv[1], L"probe") == 0) probe(devices.Get(), all);
        else if (argc == 3 && wcscmp(argv[1], L"probe-browser") == 0) {
            wchar_t* end = nullptr;
            DWORD pid = wcstoul(argv[2], &end, 10);
            auto name = imageName(pid);
            if (!pid || *end || !browser(name)) throw std::runtime_error("Expected a running browser process ID.");
            std::cout << "{\"ok\":true,\"image\":" << q(name) << ",\"render_preferences\":"
                      << preferenceJson(AppPreferences(), pid) << "}" << std::endl;
        } else if (argc == 2 && wcscmp(argv[1], L"route") == 0) {
            mutex = CreateMutexW(nullptr, TRUE, L"Local\\PulseAudioDesktopRoute");
            if (!mutex || GetLastError() == ERROR_ALREADY_EXISTS) throw std::runtime_error("Another desktop audio session owns the Windows playback route.");
            route(devices.Get(), all);
        } else rc = 2;
    } catch (const std::exception& e) {
        std::cout << "{\"ok\":false,\"error\":" << quote(e.what()) << "}" << std::endl;
        rc = 1;
    }
    if (mutex) CloseHandle(mutex);
    RoUninitialize();
    return rc;
}
