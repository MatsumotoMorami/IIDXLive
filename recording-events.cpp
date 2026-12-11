#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <cstdio>
#include <cstring>
#include <string>

// Reuse Recorder's naming rules, including CP932, grade labels and Windows names.
static std::wstring output;
static bool dateFolders, filenameTime;
static bool MakeDirectories(const std::wstring&) { return false; }
#include "../IIDXRecorder/source/recording_name.h"

namespace {
HMODULE self;
BYTE* game;
std::wstring eventPath;
bool continuous;
int activeMode = -1;

struct Hook { DWORD table, slot, original; void* callback; };
struct BuildProfile {
    const char* tag;
    DWORD timestamp, imageSize, entryPoint;
    DWORD grade, style, song, mode;
    DWORD enterStage, readersRva;
    unsigned char readers[23];
    Hook hooks[11];
};

const BuildProfile* activeBuild = nullptr;

template<typename T>
T Read(DWORD rva) {
    T value{};
    RecordingName::Read(game + rva, &value, sizeof(value));
    return value;
}

void Emit(const std::wstring& line) {
    char utf8[2048];
    const auto count = WideCharToMultiByte(CP_UTF8, 0, line.c_str(), -1, utf8, sizeof(utf8), nullptr, nullptr);
    if (count <= 1) return;
    HANDLE file = CreateFileW(eventPath.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE,
                              nullptr, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    DWORD written;
    WriteFile(file, utf8, count - 1, &written, nullptr);
    CloseHandle(file);
}

RecordingName::Metadata Metadata(int mode) {
    RecordingName::Metadata item;
    GetLocalTime(&item.started);
    item.mode = mode;
    if (!activeBuild) return item;
    if (mode == 3) {
        const int grade = Read<int>(activeBuild->grade);
        const int style = Read<int>(activeBuild->style);
        item.detail = RecordingName::Grade(grade, style == 0 ? 0 : style > 0 ? 1 : -1);
    } else if (mode == 0 || mode == 5 || mode == 6) {
        const BYTE* song = Read<const BYTE*>(activeBuild->song);
        char title[256]{};
        if (song && RecordingName::Read(song + 0x100, title, sizeof(title)) &&
            memchr(title, 0, sizeof(title))) {
            wchar_t wide[256]{};
            if (MultiByteToWideChar(932, MB_ERR_INVALID_CHARS, title, -1, wide, 256)) {
                item.detail = wide;
            }
        }
    }
    return item;
}

bool IsCourse(int mode) { return mode == 3 || mode == 7 || mode == 8; }

void Finish() {
    if (activeMode < 0) return;
    activeMode = -1;
    Emit(L"end\n");
}

unsigned char EnterStage(void* scene) {
    const int mode = Read<int>(activeBuild->mode);
    if (mode == 0 || mode == 3 || mode == 5 || mode == 6 || mode == 7 || mode == 8) {
        if (!(continuous && IsCourse(mode) && activeMode == mode)) {
            Finish();
            activeMode = mode;
            const auto item = Metadata(mode);
            Emit(L"begin\t" + RecordingName::Date(item.started) + L"\t" + RecordingName::Stem(item) + L"\n");
        }
    } else {
        Finish();
    }
    return reinterpret_cast<unsigned char(*)(void*)>(game + activeBuild->enterStage)(scene);
}

template<size_t HookIndex, int Mode>
void Leave(void* scene) {
    if (Mode == -1 ? (!continuous || !IsCourse(activeMode))
                   : (activeMode == Mode || (Mode == 7 && activeMode == 8))) {
        Finish();
    }
    reinterpret_cast<void(*)(void*)>(game + activeBuild->hooks[HookIndex].original)(scene);
}

const BuildProfile kBuilds[] = {
    {
        "010-1027",
        0x6ad9970d, 0xc5a3000, 0xadfd5c,
        0xb38f910, 0xb5b1dc4, 0xb5b1df0, 0xb5b1dc0,
        0x905ba0, 0x91b570,
        {
            0x48,0x8b,0x05,0x79,0x68,0xc9,0x0a,0xc3,0xcc,0xcc,0xcc,0xcc,0xcc,0xcc,0xcc,0xcc,
            0x8b,0x05,0x3a,0x68,0xc9,0x0a,0xc3
        },
        {
            {0xd4b4c8, 16, 0x905ba0, reinterpret_cast<void*>(&EnterStage)},
            {0xd4b2c8, 16, 0x905ba0, reinterpret_cast<void*>(&EnterStage)},
            {0xd4b3c8, 16, 0x905ba0, reinterpret_cast<void*>(&EnterStage)},
            {0xd4aec8, 16, 0x905ba0, reinterpret_cast<void*>(&EnterStage)},
            {0xd54588, 16, 0x905ba0, reinterpret_cast<void*>(&EnterStage)},
            {0xd4a648, 17, 0x900eb0, reinterpret_cast<void*>(&Leave<5, -1>)},
            {0xd26a28, 17, 0x8b2eb0, reinterpret_cast<void*>(&Leave<6, -1>)},
            {0xd222d0, 17, 0x89a5f0, reinterpret_cast<void*>(&Leave<7, 3>)},
            {0xd1b738, 17, 0x87c0c0, reinterpret_cast<void*>(&Leave<8, 7>)},
            {0xd51b90, 17, 0x8266c0, reinterpret_cast<void*>(&Leave<9, 3>)},
            {0xd54788, 17, 0x825b60, reinterpret_cast<void*>(&Leave<10, 7>)},
        },
    },
    {
        "010-1124",
        0x6af6caf8, 0xc5bd000, 0xaf15bc,
        0xb3a8980, 0xb5cae34, 0xb5cae60, 0xb5cae30,
        0x913d50, 0x929720,
        {
            0x48,0x8b,0x05,0x39,0x17,0xca,0x0a,0xc3,0xcc,0xcc,0xcc,0xcc,0xcc,0xcc,0xcc,0xcc,
            0x8b,0x05,0xfa,0x16,0xca,0x0a,0xc3
        },
        {
            {0xd5ef78, 16, 0x913d50, reinterpret_cast<void*>(&EnterStage)},
            {0xd5ed78, 16, 0x913d50, reinterpret_cast<void*>(&EnterStage)},
            {0xd5ee78, 16, 0x913d50, reinterpret_cast<void*>(&EnterStage)},
            {0xd5e978, 16, 0x913d50, reinterpret_cast<void*>(&EnterStage)},
            {0xd65a08, 16, 0x913d50, reinterpret_cast<void*>(&EnterStage)},
            {0xd5e0f8, 17, 0x90f060, reinterpret_cast<void*>(&Leave<5, -1>)},
            {0xd3a4e8, 17, 0x8c10d0, reinterpret_cast<void*>(&Leave<6, -1>)},
            {0xd35d90, 17, 0x8a8810, reinterpret_cast<void*>(&Leave<7, 3>)},
            {0xd2f1f8, 17, 0x88a2e0, reinterpret_cast<void*>(&Leave<8, 7>)},
            {0xd66540, 17, 0x833d30, reinterpret_cast<void*>(&Leave<9, 3>)},
            {0xd65930, 17, 0x8331d0, reinterpret_cast<void*>(&Leave<10, 7>)},
        },
    },
};

bool Validate(HMODULE module) {
    game = reinterpret_cast<BYTE*>(module);
    activeBuild = nullptr;
    const auto* dos = reinterpret_cast<const IMAGE_DOS_HEADER*>(game);
    if (dos->e_magic != IMAGE_DOS_SIGNATURE || dos->e_lfanew < 0 || dos->e_lfanew > 4096) return false;
    const auto* nt = reinterpret_cast<const IMAGE_NT_HEADERS64*>(game + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return false;
    const unsigned char stage[] = {0x48,0x89,0x5c,0x24,0x08,0x57,0x48,0x83,0xec,0x20,0xb2,0x01};
    for (const auto& candidate : kBuilds) {
        if (nt->FileHeader.TimeDateStamp != candidate.timestamp ||
            nt->OptionalHeader.SizeOfImage != candidate.imageSize ||
            nt->OptionalHeader.AddressOfEntryPoint != candidate.entryPoint) continue;
        if (memcmp(game + candidate.enterStage, stage, sizeof(stage))) return false;
        if (memcmp(game + candidate.readersRva, candidate.readers, sizeof(candidate.readers))) return false;
        for (const auto& hook : candidate.hooks) {
            if (Read<void*>(hook.table + hook.slot * 8) != game + hook.original) return false;
        }
        activeBuild = &candidate;
        return true;
    }
    return false;
}

bool Install(HMODULE module) {
    if (!Validate(module) || !activeBuild) return false;
    constexpr size_t hookCount = sizeof(activeBuild->hooks) / sizeof(*activeBuild->hooks);
    DWORD old[hookCount]{};
    size_t count = 0;
    for (const auto& hook : activeBuild->hooks) {
        if (!VirtualProtect(game + hook.table + hook.slot * 8, 8, PAGE_READWRITE, &old[count])) break;
        ++count;
    }
    const bool ready = count == hookCount;
    if (ready) {
        for (const auto& hook : activeBuild->hooks) {
            InterlockedExchangePointer(reinterpret_cast<void* volatile*>(game + hook.table + hook.slot * 8), hook.callback);
        }
    }
    while (count) {
        const auto& hook = activeBuild->hooks[--count];
        DWORD unused;
        VirtualProtect(game + hook.table + hook.slot * 8, 8, old[count], &unused);
    }
    return ready;
}

DWORD WINAPI Worker(void*) {
    wchar_t path[32768];
    const DWORD length = GetModuleFileNameW(self, path, 32768);
    if (!length || length >= 32768) return 0;
    std::wstring directory(path, length);
    directory.resize(directory.find_last_of(L"\\/") + 1);
    const auto ini = directory + L"IIDXRecorder.ini";
    eventPath = directory + L"IIDXRecordingEvents.tsv";
    if (GetFileAttributesW(ini.c_str()) == INVALID_FILE_ATTRIBUTES) return 0;
    if (!GetPrivateProfileIntW(L"Recorder", L"Enabled", 1, ini.c_str()) ||
        !GetPrivateProfileIntW(L"Native", L"AutoRecord", 1, ini.c_str())) return 0;
    continuous = GetPrivateProfileIntW(L"Native", L"ContinuousCourses", 1, ini.c_str()) != 0;
    filenameTime = GetPrivateProfileIntW(L"Recorder", L"FilenameTime", 0, ini.c_str()) == 1;
    for (int attempt = 0; attempt < 600; ++attempt) {
        if (auto module = GetModuleHandleW(L"bm2dx.dll")) {
            Emit(Install(module) ? L"reset\n" : L"unsupported\n");
            return 0;
        }
        Sleep(100);
    }
    return 0;
}
}

#ifdef IIDX_RECORDING_EVENTS_TEST
int main(int argc, char** argv) {
    if (argc != 2) return 2;
    HMODULE module = LoadLibraryExA(argv[1], nullptr, DONT_RESOLVE_DLL_REFERENCES);
    if (!module) return 3;
    if (!Install(module) || !activeBuild) return 4;
    for (const auto& hook : activeBuild->hooks) {
        if (Read<void*>(hook.table + hook.slot * 8) != hook.callback) return 5;
    }
    printf("PASS: %s recording scene slots and installed callbacks\n", activeBuild->tag);
    return 0;
}
#else
BOOL WINAPI DllMain(HINSTANCE module, DWORD reason, LPVOID) {
    if (reason == DLL_PROCESS_ATTACH) {
        self = module;
        DisableThreadLibraryCalls(module);
        HMODULE pinned;
        GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
                           reinterpret_cast<LPCWSTR>(&Worker), &pinned);
        if (HANDLE worker = CreateThread(nullptr, 0, Worker, nullptr, 0, nullptr)) CloseHandle(worker);
    }
    return TRUE;
}
#endif
