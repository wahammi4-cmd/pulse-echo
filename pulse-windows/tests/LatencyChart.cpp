// Build from an x64 Visual Studio Developer Command Prompt:
// cl /nologo /O2 /std:c++17 /EHsc LatencyChart.cpp user32.lib gdi32.lib /link /SUBSYSTEM:WINDOWS
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <algorithm>
#include <array>

static RECT primaryDisplay() {
    MONITORINFO monitor{};
    monitor.cbSize=sizeof(monitor);
    GetMonitorInfoW(MonitorFromPoint({0,0},MONITOR_DEFAULTTOPRIMARY),&monitor);
    return monitor.rcMonitor;
}

static RECT square(int x,int y,int half) { return {x-half,y-half,x+half,y+half}; }
static RECT centerPatch(const RECT &area) {
    int half=std::max(16,static_cast<int>(std::min(area.right,area.bottom))/16);
    return square(area.right/2,area.bottom/2,half);
}

static void fillGray(HDC dc,const RECT &area,BYTE value) {
    SetDCBrushColor(dc,RGB(value,value,value));
    FillRect(dc,&area,static_cast<HBRUSH>(GetStockObject(DC_BRUSH)));
}

static LRESULT CALLBACK chartWindow(HWND window,UINT message,WPARAM key,LPARAM info) {
    switch(message) {
    case WM_ERASEBKGND:
        return 1;
    case WM_DISPLAYCHANGE: {
        RECT screen=primaryDisplay();
        SetWindowPos(window,nullptr,screen.left,screen.top,screen.right-screen.left,screen.bottom-screen.top,
                     SWP_NOZORDER|SWP_NOACTIVATE);
        return 0;
    }
    case WM_KEYDOWN:
        if(key==VK_ESCAPE) {DestroyWindow(window);return 0;}
        if(key==VK_F8) {
            if((info&(LPARAM(1)<<30))==0) {
                SetWindowLongPtrW(window,GWLP_USERDATA,!GetWindowLongPtrW(window,GWLP_USERDATA));
                RECT r;GetClientRect(window,&r);
                RECT patch=centerPatch(r);
                InvalidateRect(window,&patch,FALSE);
                UpdateWindow(window);
            }
            return 0;
        }
        break;
    case WM_PAINT: {
        PAINTSTRUCT paint{};
        HDC dc=BeginPaint(window,&paint);
        RECT area;GetClientRect(window,&area);
        int width=area.right,height=area.bottom,side=std::min(width,height);
        fillGray(dc,area,48);
        const std::array<BYTE,4> gray={255,0,128,64};
        for(size_t i=0;i<gray.size();++i)
            fillGray(dc,square(width*int(i+1)/16,height/10,std::max(4,side/42)),gray[i]);
        fillGray(dc,centerPatch(area),GetWindowLongPtrW(window,GWLP_USERDATA)?255:0);
        SetBkMode(dc,TRANSPARENT);SetTextColor(dc,RGB(255,255,255));
        SelectObject(dc,GetStockObject(DEFAULT_GUI_FONT));
        RECT instructions{0,height/4,width,height/2-height/12};
        DrawTextW(dc,L"Echo input latency test\nPress F8 to switch the center square. Esc closes the chart.",
                  -1,&instructions,DT_CENTER|DT_TOP|DT_NOPREFIX);
        EndPaint(window,&paint);GdiFlush();
        return 0;
    }
    case WM_DESTROY:
        PostQuitMessage(0);return 0;
    }
    return DefWindowProcW(window,message,key,info);
}

int WINAPI wWinMain(HINSTANCE instance,HINSTANCE,PWSTR,int) {
    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    WNDCLASSW wc{};
    wc.lpfnWndProc=chartWindow;wc.hInstance=instance;
    wc.hCursor=LoadCursorW(nullptr,MAKEINTRESOURCEW(32512));
    wc.lpszClassName=L"PulseEchoLatencyChart";
    if(!RegisterClassW(&wc))return 1;
    RECT r=primaryDisplay();
    HWND window=CreateWindowExW(0,wc.lpszClassName,L"Echo input latency test",WS_POPUP,
                                r.left,r.top,r.right-r.left,r.bottom-r.top,nullptr,nullptr,instance,nullptr);
    if(!window)return 1;
    ShowWindow(window,SW_SHOW);
    UpdateWindow(window);
    MSG event{};
    BOOL next;
    while((next=GetMessageW(&event,nullptr,0,0))>0) {TranslateMessage(&event);DispatchMessageW(&event);}
    return next<0?1:0;
}
