#include "include/desktop_drop/desktop_drop_plugin.h"

#include <windows.h>
#include <shlobj.h>

#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <sstream>
#include <algorithm>
#include <vector>

namespace {

    using FlutterMethodChannel = std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>;


    using namespace std::literals::string_literals;

    std::string ws2s(const std::wstring &wstr) {
        if (wstr.empty()) {
            return {};
        }
        size_t pos;
        size_t begin = 0;
        std::string ret;

        int size;
        pos = wstr.find(static_cast<wchar_t>(0), begin);
        while (pos != std::wstring::npos && begin < wstr.length()) {
            std::wstring segment = std::wstring(&wstr[begin], pos - begin);
            size = WideCharToMultiByte(CP_UTF8,
                                       WC_ERR_INVALID_CHARS,
                                       &segment[0],
                                       (int) segment.size(),
                                       nullptr,
                                       0,
                                       nullptr,
                                       nullptr);
            std::string converted = std::string(size, 0);
            WideCharToMultiByte(CP_UTF8,
                                WC_ERR_INVALID_CHARS,
                                &segment[0],
                                (int) segment.size(),
                                &converted[0],
                                (int) converted.size(),
                                nullptr,
                                nullptr);
            ret.append(converted);
            ret.append({0});
            begin = pos + 1;
            pos = wstr.find(static_cast<wchar_t>(0), begin);
        }
        if (begin <= wstr.length()) {
            std::wstring segment = std::wstring(&wstr[begin], wstr.length() - begin);
            size =
                    WideCharToMultiByte(CP_UTF8,
                                        WC_ERR_INVALID_CHARS,
                                        &segment[0],
                                        (int) segment.size(),
                                        nullptr,
                                        0,
                                        nullptr,
                                        nullptr);
            std::string converted = std::string(size, 0);
            WideCharToMultiByte(CP_UTF8,
                                WC_ERR_INVALID_CHARS,
                                &segment[0],
                                (int) segment.size(),
                                &converted[0],
                                (int) converted.size(),
                                nullptr,
                                nullptr);
            ret.append(converted);
        }

        return ret;
    }

    bool IsAbsolutePath(const std::wstring &text) {
        const auto is_separator = [](wchar_t c) { return c == L'\\' || c == L'/'; };
        if (text.size() < 3) {
            return false;
        }
        if (text[0] == L'\\' && text[1] == L'\\') {
            return true;
        }
        return ((text[0] >= L'A' && text[0] <= L'Z') || (text[0] >= L'a' && text[0] <= L'z')) &&
               text[1] == L':' && is_separator(text[2]);
    }

    // The paths in the drag's plain text, or none unless every line is one.
    //
    // VS Code lists its whole selection only here. The CF_HDROP it offers is a
    // promise to download one file, which Chromium's GetData refuses unless the
    // target is asynchronous.
    //
    // Never touches the paths: this runs while the drag is only passing over,
    // and checking a network one would block both apps.
    std::vector<std::wstring> PathsFromText(IDataObject *data_object) {
        FORMATETC format = {CF_UNICODETEXT, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
        STGMEDIUM medium = {};
        if (data_object == nullptr || data_object->GetData(&format, &medium) != S_OK) {
            return {};
        }
        std::wstring text;
        if (auto *data = static_cast<const wchar_t *>(GlobalLock(medium.hGlobal))) {
            text.assign(data, wcsnlen(data, GlobalSize(medium.hGlobal) / sizeof(wchar_t)));
            GlobalUnlock(medium.hGlobal);
        }
        ReleaseStgMedium(&medium);

        std::vector<std::wstring> paths;
        std::wstringstream lines(text);
        for (std::wstring line; std::getline(lines, line);) {
            if (!line.empty() && line.back() == L'\r') {
                line.pop_back();
            }
            if (line.empty()) {
                continue;
            }
            if (!IsAbsolutePath(line)) {
                return {};
            }
            paths.push_back(line);
        }
        return paths;
    }


    class DesktopDropTarget : public IDropTarget {
    public:

        DesktopDropTarget(FlutterMethodChannel channel, HWND window_handle);

        HRESULT DragEnter(IDataObject *pDataObj, DWORD grfKeyState, POINTL pt, DWORD *pdwEffect) override;

        HRESULT DragOver(DWORD grfKeyState, POINTL pt, DWORD *pdwEffect) override;

        HRESULT DragLeave() override;

        HRESULT Drop(IDataObject *pDataObj, DWORD grfKeyState, POINTL pt, DWORD *pdwEffect) override;

        HRESULT QueryInterface(const IID &riid, void **ppvObject) override;

        ULONG AddRef() override;

        ULONG Release() override;

        virtual ~DesktopDropTarget();

    private:
        // Narrows |pdwEffect| to the effect this target performs (a copy), or
        // DROPEFFECT_NONE when the drag carries no files. Windows picks the drag
        // cursor from this value, so leaving it untouched shows the wrong icon.
        void ApplyDropEffect(DWORD *pdwEffect) const;

        FlutterMethodChannel channel_;
        HWND window_handle_;
        LONG ref_count_;
        bool need_revoke_ole_initialize_;
        bool can_accept_drop_;
        // Renders the shell's drag image (file thumbnail and "Copy to ..." label).
        // Without it the shell falls back to a dotted outline rectangle.
        IDropTargetHelper *drop_target_helper_;
    };

    class DesktopDropPlugin : public flutter::Plugin {

    public:
        static void RegisterWithRegistrar(flutter::PluginRegistrarWindows *registrar);

        explicit DesktopDropPlugin(DesktopDropTarget *target);

        ~DesktopDropPlugin() override;

    private:

        DesktopDropTarget *target_;

    };

    DesktopDropPlugin::DesktopDropPlugin(DesktopDropTarget *target) : target_(target) {
        target_->AddRef();
    }

    DesktopDropPlugin::~DesktopDropPlugin() {
        target_->Release();
    }


    // static
    void DesktopDropPlugin::RegisterWithRegistrar(
            flutter::PluginRegistrarWindows *registrar) {
        auto channel =
                std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
                        registrar->messenger(), "desktop_drop",
                        &flutter::StandardMethodCodec::GetInstance());

        HWND hwnd = nullptr;
        if (registrar->GetView()) {
            hwnd = registrar->GetView()->GetNativeWindow();
        }

        if (hwnd == nullptr) {
            // no window, no drop.
            return;
        }

        channel->SetMethodCallHandler([](const auto &call, auto result) {
            result->NotImplemented();
        });

        auto drop_target = new DesktopDropTarget(std::move(channel), hwnd);

        auto plugin = std::make_unique<DesktopDropPlugin>(drop_target);

        registrar->AddPlugin(std::move(plugin));
    }


    DesktopDropTarget::DesktopDropTarget(FlutterMethodChannel channel, HWND window_handle) : channel_(
            std::move(channel)), window_handle_(window_handle), ref_count_(0), need_revoke_ole_initialize_(false),
                                                                                             can_accept_drop_(false),
                                                                                             drop_target_helper_(
                                                                                                     nullptr) {
        auto ret = RegisterDragDrop(window_handle_, this);
        if (ret == E_OUTOFMEMORY) {
            OleInitialize(nullptr);
            ret = RegisterDragDrop(window_handle_, this);
            if (ret == 0) {
                need_revoke_ole_initialize_ = true;
            }
        }

        if (ret != 0) {
            std::cout << "RegisterDragDrop failed: " << ret << std::endl;
        }

        // Optional: the drop still works when the helper is unavailable, we just
        // lose the drag image.
        CoCreateInstance(CLSID_DragDropHelper, nullptr, CLSCTX_INPROC_SERVER,
                         IID_PPV_ARGS(&drop_target_helper_));
    }

    void DesktopDropTarget::ApplyDropEffect(DWORD *pdwEffect) const {
        if (pdwEffect == nullptr) {
            return;
        }
        // |*pdwEffect| arrives as the set of effects the source allows. Prefer a
        // copy, and fall back to whatever single effect remains available.
        if (!can_accept_drop_) {
            *pdwEffect = DROPEFFECT_NONE;
        } else *pdwEffect = DROPEFFECT_COPY;
    }

    HRESULT DesktopDropTarget::DragEnter(IDataObject *pDataObj, DWORD grfKeyState, POINTL pt, DWORD *pdwEffect) {
        FORMATETC fmtetc = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
        can_accept_drop_ = pDataObj != nullptr &&
                           (pDataObj->QueryGetData(&fmtetc) == S_OK || !PathsFromText(pDataObj).empty());
        ApplyDropEffect(pdwEffect);

        POINT point = {pt.x, pt.y};
        if (drop_target_helper_ != nullptr) {
            POINT screen_point = point;
            drop_target_helper_->DragEnter(window_handle_, pDataObj, &screen_point,
                                           pdwEffect == nullptr ? DROPEFFECT_NONE : *pdwEffect);
        }
        ScreenToClient(window_handle_, &point);
        channel_->InvokeMethod("entered", std::make_unique<flutter::EncodableValue>(
                flutter::EncodableList{
                        flutter::EncodableValue(double(point.x)),
                        flutter::EncodableValue(double(point.y))
                }
        ));
        return S_OK;
    }

    HRESULT DesktopDropTarget::DragOver(DWORD grfKeyState, POINTL pt, DWORD *pdwEffect) {
        ApplyDropEffect(pdwEffect);

        POINT point = {pt.x, pt.y};
        if (drop_target_helper_ != nullptr) {
            POINT screen_point = point;
            drop_target_helper_->DragOver(&screen_point, pdwEffect == nullptr ? DROPEFFECT_NONE : *pdwEffect);
        }
        ScreenToClient(window_handle_, &point);
        channel_->InvokeMethod("updated", std::make_unique<flutter::EncodableValue>(
                flutter::EncodableList{
                        flutter::EncodableValue(double(point.x)),
                        flutter::EncodableValue(double(point.y))
                }
        ));
        return S_OK;
    }

    HRESULT DesktopDropTarget::DragLeave() {
        if (drop_target_helper_ != nullptr) {
            drop_target_helper_->DragLeave();
        }
        can_accept_drop_ = false;
        channel_->InvokeMethod("exited", std::make_unique<flutter::EncodableValue>());
        return S_OK;
    }

    HRESULT DesktopDropTarget::Drop(IDataObject *pDataObj, DWORD grfKeyState, POINTL pt, DWORD *pdwEffect) {

        flutter::EncodableList list = {};

        // construct a FORMATETC object
        FORMATETC fmtetc = {CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
        STGMEDIUM stgmed;

        const auto text_paths = PathsFromText(pDataObj);
        can_accept_drop_ = pDataObj != nullptr &&
                           (pDataObj->QueryGetData(&fmtetc) == S_OK || !text_paths.empty());
        // Report the effect actually performed, so the source doesn't treat the
        // drop as a move or a link.
        ApplyDropEffect(pdwEffect);

        if (drop_target_helper_ != nullptr) {
            POINT screen_point = {pt.x, pt.y};
            drop_target_helper_->Drop(pDataObj, &screen_point,
                                      pdwEffect == nullptr ? DROPEFFECT_NONE : *pdwEffect);
        }

        // See if the dataobject contains any TEXT stored as a HGLOBAL
        if (can_accept_drop_) {
            // Yippie! the data is there, so go get it!
            if (pDataObj->GetData(&fmtetc, &stgmed) == S_OK) {
                // we asked for the data as a HGLOBAL, so access it appropriately
                PVOID data = GlobalLock(stgmed.hGlobal);
                if (data != nullptr) {
                    auto files = DragQueryFile(reinterpret_cast<HDROP>(data), 0xFFFFFFFF, nullptr, 0);
                    for (unsigned int i = 0; i < files; ++i) {
                        TCHAR filename[MAX_PATH];
                        DragQueryFile(reinterpret_cast<HDROP>(data), i, filename, sizeof(TCHAR) * MAX_PATH);
                        std::wstring wide(filename);
                        std::string path = ws2s(wide);
                        std::cout << "done: " << path << std::endl;
                        list.push_back(flutter::EncodableValue(path));
                    }
                    GlobalUnlock(stgmed.hGlobal);
                }

                // release the data using the COM API
                ReleaseStgMedium(&stgmed);
            }
            if (list.empty()) {
                for (const auto &path : text_paths) {
                    list.push_back(flutter::EncodableValue(ws2s(path)));
                }
            }
        }
        channel_->InvokeMethod("performOperation", std::make_unique<flutter::EncodableValue>(list));

        can_accept_drop_ = false;
        return S_OK;
    }

    HRESULT DesktopDropTarget::QueryInterface(const IID &iid, void **ppvObject) {
        if (iid == IID_IDropTarget || iid == IID_IUnknown) {
            AddRef();
            *ppvObject = this;
            return S_OK;
        } else {
            *ppvObject = nullptr;
            return E_NOINTERFACE;
        }
    }

    ULONG DesktopDropTarget::AddRef() {
        return InterlockedIncrement(&ref_count_);
    }

    ULONG DesktopDropTarget::Release() {
        LONG count = InterlockedDecrement(&ref_count_);

        if (count == 0) {
            delete this;
            return 0;
        } else {
            return count;
        }
    }

    DesktopDropTarget::~DesktopDropTarget() {
        if (drop_target_helper_ != nullptr) {
            drop_target_helper_->Release();
            drop_target_helper_ = nullptr;
        }
        RevokeDragDrop(window_handle_);
        if (need_revoke_ole_initialize_) {
            OleUninitialize();
        }
    }

}  // namespace

void DesktopDropPluginRegisterWithRegistrar(
        FlutterDesktopPluginRegistrarRef registrar) {
    DesktopDropPlugin::RegisterWithRegistrar(
            flutter::PluginRegistrarManager::GetInstance()
                    ->GetRegistrar<flutter::PluginRegistrarWindows>(registrar));

}
