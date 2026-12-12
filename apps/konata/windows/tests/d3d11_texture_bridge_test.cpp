// 独立编译桥接实现，用软件显卡和可控的渲染回调复现设备丢失及慢速光栅读取。
#include "../runner/d3d11_texture_bridge.cpp"

#include <cstdio>
#include <future>
#include <stdexcept>

namespace {
using namespace std::chrono_literals;

void Check(bool ok, const char* message) {
  if (!ok) throw std::runtime_error(message);
}

struct Renderer {
  std::atomic<int> frames{0};
  std::atomic<int> active{0};
  std::atomic<bool> drawing{false};
  std::atomic<bool> concurrent_detach{false};
  std::atomic<int> fail_on{0};
  std::function<void()> request;
  std::shared_future<void> gate;
  std::promise<void> entered;

  static Renderer& From(mpv_render_context* ctx) {
    return *reinterpret_cast<Renderer*>(ctx);
  }

  MpvRenderSymbols Symbols() {
    MpvRenderSymbols symbols;
    symbols.create = [](mpv_render_context** out, mpv_handle* handle,
                        mpv_render_param*) {
      auto* renderer = reinterpret_cast<Renderer*>(handle);
      if (renderer->active.exchange(1)) return -1;
      *out = reinterpret_cast<mpv_render_context*>(renderer);
      return 0;
    };
    symbols.set_update_callback = [](mpv_render_context* ctx,
                                     mpv_render_update_fn cb, void* data) {
      if (cb) From(ctx).request = [=] { cb(data); };
      if (!cb && From(ctx).drawing) From(ctx).concurrent_detach = true;
    };
    symbols.update = [](mpv_render_context*) -> uint64_t {
      return MPV_RENDER_UPDATE_FRAME;
    };
    symbols.render = [](mpv_render_context* ctx, mpv_render_param* params) {
      auto& self = From(ctx);
      int frame = ++self.frames;
      if (frame == self.fail_on) return -1;
      if (params[0].type == MPV_RENDER_PARAM_SW_SIZE) {
        *static_cast<uint8_t*>(params[3].data) = static_cast<uint8_t>(frame);
      }
      if (self.gate.valid()) {
        self.drawing = true;
        self.entered.set_value();
        self.gate.wait();
        self.drawing = false;
      }
      return 0;
    };
    symbols.report_swap = [](mpv_render_context*) {};
    symbols.free = [](mpv_render_context* ctx) { --From(ctx).active; };
    return symbols;
  }
};

class Registrar : public flutter::TextureRegistrar {
 public:
  int registered = 0;
  int removed = 0;
  bool reject_gpu = false;
  flutter::TextureVariant* current = nullptr;
  std::mutex mutex;
  std::condition_variable cv;
  int ready = 0;

  int64_t RegisterTexture(flutter::TextureVariant* texture) override {
    if (reject_gpu && std::holds_alternative<flutter::GpuSurfaceTexture>(*texture)) {
      return -1;
    }
    current = texture;
    return ++registered;
  }

  void UnregisterTexture(int64_t, std::function<void()> done) override {
    ++removed;
    done();
  }
  bool UnregisterTexture(int64_t) override { return false; }

  bool MarkTextureFrameAvailable(int64_t) override {
    std::lock_guard<std::mutex> lock(mutex);
    ++ready;
    cv.notify_all();
    return true;
  }

  void Await(int count) {
    std::unique_lock<std::mutex> lock(mutex);
    Check(cv.wait_for(lock, 5s, [&] { return ready >= count; }),
          "等待渲染帧超时");
  }

  FlutterDesktopGpuSurfaceDescriptor Pin() {
    const auto& texture = std::get<flutter::GpuSurfaceTexture>(*current);
    const auto* desc = texture.ObtainDescriptor(0, 0);
    Check(desc && desc->release_callback, "共享帧未交付");
    return *desc;
  }
};

bool Acquire(Microsoft::WRL::ComPtr<ID3D11Device>* device,
             Microsoft::WRL::ComPtr<ID3D11DeviceContext>* context,
             std::string* adapter) {
  *adapter = "软件测试显卡";
  return SUCCEEDED(D3D11CreateDevice(
      nullptr, D3D_DRIVER_TYPE_WARP, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
      nullptr, 0, D3D11_SDK_VERSION, device->GetAddressOf(), nullptr,
      context->GetAddressOf()));
}
}  // 命名空间

class D3D11TextureBridgeTest {
 public:
  using Session = D3D11TextureBridge::RenderSession;
  Renderer renderer;
  Registrar registrar;
  std::shared_ptr<Session> session = std::make_shared<Session>(
      1, nullptr, reinterpret_cast<mpv_handle*>(&renderer), renderer.Symbols(),
      nullptr, &registrar, 32, 32, nullptr, &Acquire, nullptr);

  ~D3D11TextureBridgeTest() {
    if (session) session->Dispose();
  }

  void Start(bool software = false) {
    std::string error;
    Check(session->Initialize(software, "d3d11_10bit", &error),
          "无法初始化渲染会话");
    registrar.Await(1);
    if (!software && !registrar.reject_gpu) {
      Check(session->backend() != "sw", "未进入共享纹理管线");
    }
  }

  void Recover() {
    renderer.fail_on = 2;
    Start();
    auto id = session->texture_id();
    session->Resize(33, 32);
    registrar.Await(2);
    Check(session->texture_id() == id && registrar.registered == 1 &&
              session->backend() != "sw", "重建后重复注册或丢失原纹理");
    auto held = registrar.Pin();
    renderer.fail_on = renderer.frames + 1;
    session->Resize(34, 32);
    registrar.Await(3);
    const bool switched = session->backend() == "sw" &&
                          session->texture_id() != id && registrar.removed == 1;
    session->Dispose();
    session.reset();
    held.release_callback(held.release_context);
    Check(switched && registrar.registered == 2 && registrar.removed == 2 &&
              renderer.active == 0, "软件回退或注销数量错误");
  }

  void Reject() {
    registrar.reject_gpu = true;
    Start();
    Check(session->backend() == "sw" && renderer.active == 1,
          "注册失败未回退软件渲染");
  }

  void Descriptor() {
    Start();
    const auto& texture = std::get<flutter::GpuSurfaceTexture>(*registrar.current);
    const auto* desc = texture.ObtainDescriptor(0, 0);
    Check(desc && desc->release_callback, "未获得共享纹理描述符");
    // 桌面引擎打开句柄后立即归还，随后才读取原描述符上的可见尺寸。
    desc->release_callback(desc->release_context);
    Check(desc->visible_width == 32 && desc->visible_height == 32,
          "归还句柄后丢失可见尺寸");
  }

  void BusySlots() {
    Start();
    std::vector<FlutterDesktopGpuSurfaceDescriptor> frames;
    bool unique = true;
    for (int i = 1; i <= 4; ++i) {
      if (i > 1) renderer.request();
      registrar.Await(i);
      auto frame = registrar.Pin();
      for (const auto& held : frames) {
        if (held.handle == frame.handle) unique = false;
      }
      frames.push_back(frame);
    }
    for (const auto& frame : frames) {
      frame.release_callback(frame.release_context);
    }
    Check(unique, "共享纹理槽在归还前被重新写入");
  }

  void SlowReader() {
    Start(true);
    auto& texture = std::get<flutter::PixelBufferTexture>(*registrar.current);
    auto frame = *texture.CopyPixelBuffer(0, 0);
    session->Resize(33, 32);
    registrar.Await(2);
    session->Resize(32, 32);
    registrar.Await(3);
    session->Dispose();
    session.reset();
    bool intact = frame.release_callback && frame.buffer[0] == 1;
    if (frame.release_callback) frame.release_callback(frame.release_context);
    Check(intact && frame.release_callback, "软件帧在归还前被覆盖");
  }

  void Cache() {
    D3D11TextureBridge bridge(nullptr, nullptr, nullptr);
    Microsoft::WRL::ComPtr<ID3D11Device> device;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> context;
    std::string name;
    Check(Acquire(&device, &context, &name), "创建缓存测试设备失败");
    auto* original = device.Get();
    bridge.RecycleD3D11Device(std::move(device), std::move(context), name);
    auto* timer = bridge.idle_device_timer_;
    Check(timer != nullptr, "未设置设备回收计时器");
    Check(bridge.AcquireReusableD3D11Device(&device, &context, &name) &&
              device.Get() == original, "未复用已缓存设备");
    bridge.RecycleD3D11Device(std::move(device), std::move(context), name);
    D3D11TextureBridge::OnIdleDeviceTimerCallback(nullptr, &bridge, timer);
    {
      std::lock_guard<std::mutex> lock(bridge.device_cache_mutex_);
      Check(bridge.idle_device_timer_ == timer &&
                bridge.cached_device_.Get() == original, "过期通知清掉新缓存");
      bridge.device_deadline_ = std::chrono::steady_clock::now() + 10ms;
      bridge.ArmIdleTimerLocked(10ms);
    }
    for (int i = 0; i < 200; ++i) {
      std::this_thread::sleep_for(10ms);
      std::lock_guard<std::mutex> lock(bridge.device_cache_mutex_);
      if (!bridge.cached_device_ && !bridge.cached_context_) return;
    }
    Check(false, "到期未释放设备");
  }

  void Drain() {
    struct Pending {
      std::promise<void> started;
      std::promise<void> proceed;
    } pending;
    D3D11TextureBridge bridge(nullptr, nullptr, nullptr);
    bridge.idle_device_timer_ = CreateThreadpoolTimer(
        [](PTP_CALLBACK_INSTANCE, void* state, PTP_TIMER) {
          auto* wait = static_cast<Pending*>(state);
          wait->started.set_value();
          wait->proceed.get_future().wait();
        },
        &pending, nullptr);
    Check(bridge.idle_device_timer_ != nullptr, "创建回调失败");
    FILETIME now{};
    SetThreadpoolTimer(bridge.idle_device_timer_, &now, 0, 0);
    auto started = pending.started.get_future().wait_for(5s);
    bridge.ClearCachedD3D11Device(false);
    auto closing = std::async(std::launch::async, [&] { bridge.Shutdown(); });
    auto state = closing.wait_for(150ms);
    pending.proceed.set_value();
    closing.get();
    Check(started == std::future_status::ready &&
              state == std::future_status::timeout &&
              bridge.idle_device_timer_ == nullptr, "退出未等待在途回调");
  }

  void Stop() {
    std::promise<void> release;
    renderer.gate = release.get_future().share();
    std::string error;
    Check(session->Initialize(true, "sw", &error), "软件渲染初始化失败");
    auto started = renderer.entered.get_future().wait_for(5s);
    auto closing = std::async(std::launch::async, [this] { session->Dispose(); });
    auto state = closing.wait_for(150ms);
    release.set_value();
    closing.get();
    Check(started == std::future_status::ready &&
              state == std::future_status::timeout &&
              !renderer.concurrent_detach && renderer.active == 0,
          "渲染未结束就并发解绑了回调");
  }
};

int main() {
  using Test = D3D11TextureBridgeTest;
  int failed = 0;
  for (auto run : {&Test::Descriptor, &Test::Recover, &Test::Reject, &Test::BusySlots,
                   &Test::SlowReader, &Test::Stop, &Test::Cache, &Test::Drain}) {
    try {
      Test test;
      (test.*run)();
    } catch (const std::exception& error) {
      std::fprintf(stderr, "失败：%s\n", error.what());
      ++failed;
    }
  }
  std::printf("渲染生命周期测试失败数：%d\n", failed);
  return failed ? 1 : 0;
}
