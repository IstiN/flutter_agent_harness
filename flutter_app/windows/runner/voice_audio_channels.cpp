#include "voice_audio_channels.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <mmsystem.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace {

constexpr int kMicSampleRate = 16000;
constexpr int kMicMaxSeconds = 120;

std::string Utf8FromWide(const std::wstring& wide) {
  if (wide.empty()) return {};
  const int size = WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                                       static_cast<int>(wide.size()), nullptr,
                                       0, nullptr, nullptr);
  if (size <= 0) return {};
  std::string out(static_cast<size_t>(size), '\0');
  WideCharToMultiByte(CP_UTF8, 0, wide.c_str(),
                      static_cast<int>(wide.size()), out.data(), size,
                      nullptr, nullptr);
  return out;
}

void PutLe16(std::array<uint8_t, 44>& out, size_t offset, uint16_t value) {
  out[offset] = static_cast<uint8_t>(value & 0xFF);
  out[offset + 1] = static_cast<uint8_t>((value >> 8) & 0xFF);
}

void PutLe32(std::array<uint8_t, 44>& out, size_t offset, uint32_t value) {
  out[offset] = static_cast<uint8_t>(value & 0xFF);
  out[offset + 1] = static_cast<uint8_t>((value >> 8) & 0xFF);
  out[offset + 2] = static_cast<uint8_t>((value >> 16) & 0xFF);
  out[offset + 3] = static_cast<uint8_t>((value >> 24) & 0xFF);
}

std::array<uint8_t, 44> WavHeader(uint32_t data_bytes) {
  std::array<uint8_t, 44> h{};
  const char riff[] = "RIFF";
  const char wave[] = "WAVEfmt ";
  const char data[] = "data";
  for (size_t i = 0; i < 4; ++i) h[i] = static_cast<uint8_t>(riff[i]);
  PutLe32(h, 4, 36 + data_bytes);
  for (size_t i = 0; i < 8; ++i) h[8 + i] = static_cast<uint8_t>(wave[i]);
  PutLe32(h, 16, 16);
  PutLe16(h, 20, 1);
  PutLe16(h, 22, 1);
  PutLe32(h, 24, kMicSampleRate);
  PutLe32(h, 28, kMicSampleRate * 2);
  PutLe16(h, 32, 2);
  PutLe16(h, 34, 16);
  for (size_t i = 0; i < 4; ++i) h[36 + i] = static_cast<uint8_t>(data[i]);
  PutLe32(h, 40, data_bytes);
  return h;
}

const flutter::EncodableValue* Lookup(const flutter::EncodableMap& map,
                                      const char* key) {
  auto it = map.find(flutter::EncodableValue(std::string(key)));
  if (it == map.end()) return nullptr;
  return &it->second;
}

std::string MapString(const flutter::EncodableMap& map, const char* key,
                      const std::string& fallback = {}) {
  const auto* value = Lookup(map, key);
  if (!value) return fallback;
  if (const auto* s = std::get_if<std::string>(value)) return *s;
  return fallback;
}

double MapDouble(const flutter::EncodableMap& map, const char* key,
                 double fallback) {
  const auto* value = Lookup(map, key);
  if (!value) return fallback;
  if (const auto* d = std::get_if<double>(value)) return *d;
  if (const auto* i = std::get_if<int32_t>(value)) return static_cast<double>(*i);
  if (const auto* i = std::get_if<int64_t>(value)) return static_cast<double>(*i);
  return fallback;
}

int MapInt(const flutter::EncodableMap& map, const char* key, int fallback) {
  const auto* value = Lookup(map, key);
  if (!value) return fallback;
  if (const auto* i = std::get_if<int32_t>(value)) return *i;
  if (const auto* i = std::get_if<int64_t>(value)) return static_cast<int>(*i);
  if (const auto* d = std::get_if<double>(value)) return static_cast<int>(*d);
  return fallback;
}

// ── fah/mic ──────────────────────────────────────────────────────────────

class MicChannel {
 public:
  explicit MicChannel(flutter::FlutterEngine* engine) : engine_(engine) {}

  ~MicChannel() { StopInternal(); }

  void Register() {
    channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        engine_->messenger(), "fah/mic",
        &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler(
        [this](const flutter::MethodCall<flutter::EncodableValue>& call,
               std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                   result) {
          Handle(call, std::move(result));
        });
  }

  void Shutdown() { StopInternal(); }

 private:
  struct Buffer {
    std::vector<int16_t> samples;
    WAVEHDR header{};
  };

  static void CALLBACK WaveInProc(HWAVEIN wave_in, UINT message,
                                  DWORD_PTR instance, DWORD_PTR param1,
                                  DWORD_PTR /*param2*/) {
    if (message != WIM_DATA) return;
    auto* self = reinterpret_cast<MicChannel*>(instance);
    auto* header = reinterpret_cast<WAVEHDR*>(param1);
    self->OnData(wave_in, header);
  }

  void Handle(const flutter::MethodCall<flutter::EncodableValue>& call,
              std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                  result) {
    const std::string& method = call.method_name();
    if (method == "isAvailable") {
      result->Success(flutter::EncodableValue(true));
      return;
    }
    if (method == "requestAccess") {
      result->Success(flutter::EncodableValue(waveInGetNumDevs() > 0));
      return;
    }
    if (method == "startRecording") {
      const std::string error = StartRecording();
      if (!error.empty()) {
        result->Error("record_failed", error);
      } else {
        result->Success();
      }
      return;
    }
    if (method == "stopRecording") {
      flutter::EncodableValue value;
      if (!StopRecording(&value)) {
        result->Error("not_recording", "no recording is in progress");
      } else {
        result->Success(value);
      }
      return;
    }
    if (method == "recordingLevel") {
      MaybeAutoStop();
      double level = 0;
      bool active = false;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        active = recording_;
        level = level_;
      }
      if (!active) {
        result->Success(flutter::EncodableValue());
      } else {
        result->Success(flutter::EncodableValue(level));
      }
      return;
    }
    if (method == "recordingPath") {
      MaybeAutoStop();
      std::string path;
      bool active = false;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        active = recording_;
        path = path_utf8_;
      }
      if (!active || path.empty()) {
        result->Success(flutter::EncodableValue());
      } else {
        result->Success(flutter::EncodableValue(path));
      }
      return;
    }
    result->NotImplemented();
  }

  std::string StartRecording() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (recording_) return "a recording is already in progress";
    if (waveInGetNumDevs() == 0) return "no microphone input device";
    wchar_t temp[MAX_PATH] = {};
    const DWORD len = GetTempPathW(MAX_PATH, temp);
    if (len == 0 || len >= MAX_PATH) return "no temporary directory";
    std::wstring path = std::wstring(temp) + L"fah-mic-" +
                        std::to_wstring(GetTickCount64()) + L".wav";
    FILE* file = nullptr;
    if (_wfopen_s(&file, path.c_str(), L"wb") != 0 || file == nullptr) {
      return "cannot create recording file";
    }
    const auto header = WavHeader(0);
    fwrite(header.data(), 1, header.size(), file);
    fflush(file);

    WAVEFORMATEX format{};
    format.wFormatTag = WAVE_FORMAT_PCM;
    format.nChannels = 1;
    format.nSamplesPerSec = kMicSampleRate;
    format.wBitsPerSample = 16;
    format.nBlockAlign = 2;
    format.nAvgBytesPerSec = kMicSampleRate * 2;

    HWAVEIN wave_in = nullptr;
    MMRESULT open = waveInOpen(&wave_in, WAVE_MAPPER, &format,
                               reinterpret_cast<DWORD_PTR>(WaveInProc),
                               reinterpret_cast<DWORD_PTR>(this),
                               CALLBACK_FUNCTION);
    if (open != MMSYSERR_NOERROR || wave_in == nullptr) {
      fclose(file);
      DeleteFileW(path.c_str());
      return "waveInOpen failed";
    }

    buffers_.clear();
    for (int i = 0; i < 4; ++i) {
      auto buffer = std::make_unique<Buffer>();
      buffer->samples.resize(1600);
      buffer->header.lpData =
          reinterpret_cast<LPSTR>(buffer->samples.data());
      buffer->header.dwBufferLength =
          static_cast<DWORD>(buffer->samples.size() * sizeof(int16_t));
      buffer->header.dwUser = reinterpret_cast<DWORD_PTR>(buffer.get());
      if (waveInPrepareHeader(wave_in, &buffer->header, sizeof(WAVEHDR)) !=
          MMSYSERR_NOERROR) {
        waveInClose(wave_in);
        fclose(file);
        DeleteFileW(path.c_str());
        buffers_.clear();
        return "waveInPrepareHeader failed";
      }
      if (waveInAddBuffer(wave_in, &buffer->header, sizeof(WAVEHDR)) !=
          MMSYSERR_NOERROR) {
        waveInUnprepareHeader(wave_in, &buffer->header, sizeof(WAVEHDR));
        waveInClose(wave_in);
        fclose(file);
        DeleteFileW(path.c_str());
        buffers_.clear();
        return "waveInAddBuffer failed";
      }
      buffers_.push_back(std::move(buffer));
    }

    if (waveInStart(wave_in) != MMSYSERR_NOERROR) {
      for (auto& b : buffers_) {
        waveInUnprepareHeader(wave_in, &b->header, sizeof(WAVEHDR));
      }
      buffers_.clear();
      waveInClose(wave_in);
      fclose(file);
      DeleteFileW(path.c_str());
      return "waveInStart failed";
    }

    wave_in_ = wave_in;
    file_ = file;
    path_wide_ = path;
    path_utf8_ = Utf8FromWide(path);
    samples_ = 0;
    level_ = 0;
    started_at_ = std::chrono::steady_clock::now();
    recording_ = true;
    stopping_ = false;
    has_last_ = false;
    return {};
  }

  void OnData(HWAVEIN wave_in, WAVEHDR* header) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!recording_ || file_ == nullptr) return;
    if (header->dwBytesRecorded > 0) {
      const size_t bytes = static_cast<size_t>(header->dwBytesRecorded);
      fwrite(header->lpData, 1, bytes, file_);
      fflush(file_);
      const auto* samples =
          reinterpret_cast<const int16_t*>(header->lpData);
      const size_t count = bytes / sizeof(int16_t);
      double sum = 0;
      for (size_t i = 0; i < count; ++i) {
        const double v = static_cast<double>(samples[i]) / 32768.0;
        sum += v * v;
      }
      if (count > 0) {
        level_ = static_cast<float>(
            std::min(1.0, std::sqrt(sum / static_cast<double>(count)) * 4.0));
      }
      samples_ += count;
    }
    header->dwBytesRecorded = 0;
    if (!stopping_ && wave_in_ != nullptr) {
      // The buffer stays prepared for the lifetime of the take; re-arming
      // it after WIM_DATA keeps the capture stream hot without a gap.
      waveInAddBuffer(wave_in, header, sizeof(WAVEHDR));
    }
  }

  void MaybeAutoStop() {
    bool should_stop = false;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (recording_) {
        const auto elapsed = std::chrono::duration_cast<std::chrono::seconds>(
                                 std::chrono::steady_clock::now() -
                                 started_at_)
                                 .count();
        should_stop = elapsed >= kMicMaxSeconds;
      }
    }
    if (should_stop) {
      flutter::EncodableValue ignored;
      StopRecording(&ignored, true);
    }
  }

  bool StopRecording(flutter::EncodableValue* out, bool remember = false) {
    HWAVEIN wave_in = nullptr;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (!recording_) {
        if (has_last_) {
          *out = last_result_;
          has_last_ = false;
          return true;
        }
        return false;
      }
      stopping_ = true;
      wave_in = wave_in_;
    }

    if (wave_in != nullptr) {
      waveInStop(wave_in);
      waveInReset(wave_in);
    }

    int64_t frame_count = 0;
    int duration_ms = 0;
    std::string path;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (wave_in_ != nullptr) {
        for (auto& buffer : buffers_) {
          waveInUnprepareHeader(wave_in_, &buffer->header, sizeof(WAVEHDR));
        }
        buffers_.clear();
        waveInClose(wave_in_);
        wave_in_ = nullptr;
      }
      if (file_ != nullptr) {
        fflush(file_);
        fseek(file_, 0, SEEK_SET);
        const uint32_t data_bytes = static_cast<uint32_t>(samples_ * 2);
        const auto header = WavHeader(data_bytes);
        fwrite(header.data(), 1, header.size(), file_);
        fflush(file_);
        fclose(file_);
        file_ = nullptr;
      }
      frame_count = samples_;
      duration_ms = static_cast<int>(
          std::chrono::duration_cast<std::chrono::milliseconds>(
              std::chrono::steady_clock::now() - started_at_)
              .count());
      path = path_utf8_;
      recording_ = false;
      stopping_ = false;
      level_ = 0;
    }

    flutter::EncodableMap map;
    map[flutter::EncodableValue("path")] = flutter::EncodableValue(path);
    map[flutter::EncodableValue("durationMs")] =
        flutter::EncodableValue(duration_ms);
    map[flutter::EncodableValue("sampleRate")] =
        flutter::EncodableValue(kMicSampleRate);
    last_result_ = flutter::EncodableValue(map);
    has_last_ = remember;
    *out = last_result_;
    (void)frame_count;
    return true;
  }

  void StopInternal() {
    flutter::EncodableValue ignored;
    StopRecording(&ignored);
  }

  flutter::FlutterEngine* engine_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::mutex mutex_;
  HWAVEIN wave_in_ = nullptr;
  FILE* file_ = nullptr;
  std::wstring path_wide_;
  std::string path_utf8_;
  std::vector<std::unique_ptr<Buffer>> buffers_;
  std::chrono::steady_clock::time_point started_at_{};
  int64_t samples_ = 0;
  float level_ = 0;
  bool recording_ = false;
  bool stopping_ = false;
  bool has_last_ = false;
  flutter::EncodableValue last_result_;
};

// ── fah/stream_audio ────────────────────────────────────────────────────

std::vector<int16_t> ResampleForSpeed(const std::vector<int16_t>& input,
                                      double speed) {
  if (input.empty()) return {};
  if (std::abs(speed - 1.0) < 0.001) return input;
  const double rate = std::clamp(speed, 0.5, 2.0);
  const size_t out_count = std::max<size_t>(
      1, static_cast<size_t>(std::llround(input.size() / rate)));
  std::vector<int16_t> output(out_count);
  for (size_t i = 0; i < out_count; ++i) {
    const double pos =
        out_count > 1
            ? static_cast<double>(i) * (input.size() - 1) / (out_count - 1)
            : 0.0;
    const size_t index = static_cast<size_t>(pos);
    const size_t next = std::min(input.size() - 1, index + 1);
    const double frac = pos - static_cast<double>(index);
    output[i] = static_cast<int16_t>(
        static_cast<double>(input[index]) +
        (static_cast<double>(input[next]) - input[index]) * frac);
  }
  return output;
}

class StreamAudioPlayer {
 public:
  explicit StreamAudioPlayer(flutter::FlutterEngine* engine) : engine_(engine) {
    format_.wFormatTag = WAVE_FORMAT_PCM;
    format_.nChannels = 1;
    format_.nSamplesPerSec = 24000;
    format_.wBitsPerSample = 16;
    format_.nBlockAlign = 2;
    format_.nAvgBytesPerSec = 48000;
  }

  ~StreamAudioPlayer() { Stop(); }

  void Start(int sample_rate, int channels, double speed,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
    Stop();
    format_.nChannels = static_cast<WORD>(std::max(1, channels));
    format_.nSamplesPerSec = static_cast<DWORD>(std::max(8000, sample_rate));
    format_.wBitsPerSample = 16;
    format_.nBlockAlign =
        static_cast<WORD>(format_.nChannels * sizeof(int16_t));
    format_.nAvgBytesPerSec = format_.nSamplesPerSec * format_.nBlockAlign;
    speed_ = std::clamp(speed, 0.5, 2.0);
    volume_ = 1.0;

    MMRESULT open = waveOutOpen(&wave_out_, WAVE_MAPPER, &format_, 0, 0,
                                CALLBACK_NULL);
    if (open != MMSYSERR_NOERROR || wave_out_ == nullptr) {
      wave_out_ = nullptr;
      result->Error("start_failed", "waveOutOpen failed");
      return;
    }
    {
      std::lock_guard<std::mutex> lock(mutex_);
      stop_requested_ = false;
      running_ = true;
      played_frames_ = 0;
      completed_frames_ = 0;
      total_enqueued_ = 0;
    }
    worker_ = std::thread([this]() { Run(); });
    result->Success();
  }

  void Push(const std::vector<uint8_t>& bytes) {
    if (bytes.size() < 2) return;
    std::vector<int16_t> samples(bytes.size() / 2);
    memcpy(samples.data(), bytes.data(), samples.size() * sizeof(int16_t));
    double speed = 1.0;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (!running_) return;
      speed = speed_;
    }
    samples = ResampleForSpeed(samples, speed);
    if (samples.empty()) return;
    auto buffer = std::make_shared<Buffer>();
    buffer->samples = std::move(samples);
    buffer->header.lpData =
        reinterpret_cast<LPSTR>(buffer->samples.data());
    buffer->header.dwBufferLength =
        static_cast<DWORD>(buffer->samples.size() * sizeof(int16_t));
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (!running_) return;
      total_enqueued_ += buffer->samples.size();
      queue_.push_back(std::move(buffer));
    }
    cv_.notify_one();
  }

  void Drain(std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (!running_ || played_frames_ >= total_enqueued_) {
      result->Success();
      return;
    }
    drains_.push_back(
        DrainRequest{total_enqueued_, std::shared_ptr<flutter::MethodResult<
                                           flutter::EncodableValue>>(
                                           result.release())});
    cv_.notify_one();
  }

  void SetVolume(double volume) {
    volume_ = std::clamp(volume, 0.0, 1.0);
    if (wave_out_ != nullptr) {
      const DWORD value = static_cast<DWORD>(volume_ * 0xFFFF);
      waveOutSetVolume(wave_out_, value | (value << 16));
    }
  }

  void SetSpeed(double speed) {
    std::lock_guard<std::mutex> lock(mutex_);
    speed_ = std::clamp(speed, 0.5, 2.0);
  }

  void Pause() {
    if (wave_out_ != nullptr) waveOutPause(wave_out_);
  }

  void Resume() {
    if (wave_out_ != nullptr) waveOutRestart(wave_out_);
  }

  void Stop() {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (!running_ && !worker_.joinable()) return;
      stop_requested_ = true;
      running_ = false;
    }
    cv_.notify_all();
    if (worker_.joinable() && worker_.get_id() != std::this_thread::get_id()) {
      worker_.join();
    }
    if (wave_out_ != nullptr) {
      waveOutReset(wave_out_);
      {
        std::lock_guard<std::mutex> lock(mutex_);
        for (auto& buffer : active_) {
          waveOutUnprepareHeader(wave_out_, &buffer->header, sizeof(WAVEHDR));
        }
        active_.clear();
      }
      waveOutClose(wave_out_);
      wave_out_ = nullptr;
    }
    std::lock_guard<std::mutex> lock(mutex_);
    queue_.clear();
    active_.clear();
    ResolveDrainsLocked();
  }

 private:
  struct Buffer {
    std::vector<int16_t> samples;
    WAVEHDR header{};
  };

  struct DrainRequest {
    uint64_t target;
    std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  };

  void ResolveDrainsLocked() {
    std::vector<std::shared_ptr<flutter::MethodResult<flutter::EncodableValue>>>
        to_resolve;
    for (auto it = drains_.begin(); it != drains_.end();) {
      if (it->target <= played_frames_ || !running_) {
        to_resolve.push_back(std::move(it->result));
        it = drains_.erase(it);
      } else {
        ++it;
      }
    }
    for (auto& result : to_resolve) {
      engine_->PostPlatformThreadTask([result]() { result->Success(); });
    }
  }

  void Run() {
    while (true) {
      std::vector<std::shared_ptr<Buffer>> to_write;
      bool stopping = false;
      {
        std::unique_lock<std::mutex> lock(mutex_);
        stopping = stop_requested_;
        while (!queue_.empty() && active_.size() < 8) {
          to_write.push_back(queue_.front());
          queue_.pop_front();
        }
      }
      if (stopping) break;

      for (auto& buffer : to_write) {
        if (wave_out_ == nullptr) break;
        buffer->header.dwFlags = 0;
        buffer->header.dwBytesRecorded = 0;
        if (waveOutPrepareHeader(wave_out_, &buffer->header,
                                 sizeof(WAVEHDR)) == MMSYSERR_NOERROR) {
          if (waveOutWrite(wave_out_, &buffer->header, sizeof(WAVEHDR)) ==
              MMSYSERR_NOERROR) {
            std::lock_guard<std::mutex> lock(mutex_);
            active_.push_back(buffer);
          } else {
            waveOutUnprepareHeader(wave_out_, &buffer->header,
                                   sizeof(WAVEHDR));
            std::lock_guard<std::mutex> lock(mutex_);
            completed_frames_ += buffer->samples.size();
          }
        } else {
          std::lock_guard<std::mutex> lock(mutex_);
          completed_frames_ += buffer->samples.size();
        }
      }

      MMTIME time{};
      time.wType = TIME_SAMPLES;
      uint64_t played = played_frames_;
      if (wave_out_ != nullptr &&
          waveOutGetPosition(wave_out_, &time, sizeof(MMTIME)) ==
              MMSYSERR_NOERROR) {
        if (time.wType == TIME_SAMPLES) {
          played = time.u.sample;
        } else if (time.wType == TIME_BYTES) {
          played = time.u.cb / std::max<DWORD>(1, format_.nBlockAlign);
        } else if (time.wType == TIME_MS) {
          played = static_cast<uint64_t>(time.u.ms) *
                   format_.nSamplesPerSec / 1000;
        }
      }

      {
        std::lock_guard<std::mutex> lock(mutex_);
        played_frames_ =
            std::max({played_frames_, played, completed_frames_});
        for (auto it = active_.begin(); it != active_.end();) {
          if ((it->get()->header.dwFlags & WHDR_DONE) != 0) {
            completed_frames_ += it->get()->samples.size();
            if (wave_out_ != nullptr) {
              waveOutUnprepareHeader(wave_out_, &it->get()->header,
                                     sizeof(WAVEHDR));
            }
            it = active_.erase(it);
          } else {
            ++it;
          }
        }
        played_frames_ = std::max(played_frames_, completed_frames_);
        ResolveDrainsLocked();
      }

      std::unique_lock<std::mutex> lock(mutex_);
      cv_.wait_for(lock, std::chrono::milliseconds(10),
                   [this]() { return stop_requested_.load(); });
      if (stop_requested_) break;
    }
  }

  flutter::FlutterEngine* engine_;
  WAVEFORMATEX format_{};
  HWAVEOUT wave_out_ = nullptr;
  std::mutex mutex_;
  std::condition_variable cv_;
  std::thread worker_;
  std::deque<std::shared_ptr<Buffer>> queue_;
  std::vector<std::shared_ptr<Buffer>> active_;
  std::vector<DrainRequest> drains_;
  uint64_t played_frames_ = 0;
  uint64_t completed_frames_ = 0;
  uint64_t total_enqueued_ = 0;
  double speed_ = 1.0;
  double volume_ = 1.0;
  std::atomic<bool> stop_requested_{false};
  bool running_ = false;
};

class StreamAudioHub {
 public:
  explicit StreamAudioHub(flutter::FlutterEngine* engine) : engine_(engine) {
    channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        engine_->messenger(), "fah/stream_audio",
        &flutter::StandardMethodCodec::GetInstance());
    channel_->SetMethodCallHandler(
        [this](const flutter::MethodCall<flutter::EncodableValue>& call,
               std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                   result) {
          Handle(call, std::move(result));
        });
  }

  ~StreamAudioHub() { Shutdown(); }

  void Shutdown() {
    for (auto& entry : players_) entry.second->Stop();
    players_.clear();
  }

 private:
  StreamAudioPlayer* Player(const std::string& stream_id) {
    auto it = players_.find(stream_id);
    if (it != players_.end()) return it->second.get();
    auto created = std::make_unique<StreamAudioPlayer>(engine_);
    auto* raw = created.get();
    players_[stream_id] = std::move(created);
    return raw;
  }

  void Handle(const flutter::MethodCall<flutter::EncodableValue>& call,
              std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                  result) {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    static const flutter::EncodableMap empty;
    const auto& map = args ? *args : empty;
    const std::string stream_id = MapString(map, "streamId", "default");
    const std::string& method = call.method_name();
    if (method == "start") {
      const int sample_rate = MapInt(map, "sampleRate", 24000);
      const int channels = MapInt(map, "channels", 1);
      const double speed = MapDouble(map, "speed", 1.0);
      Player(stream_id)->Start(sample_rate, channels, speed, std::move(result));
      return;
    }
    if (method == "push") {
      const auto* pcm = Lookup(map, "pcm");
      if (pcm != nullptr) {
        if (const auto* bytes = std::get_if<std::vector<uint8_t>>(pcm)) {
          Player(stream_id)->Push(*bytes);
        }
      }
      result->Success();
      return;
    }
    if (method == "drain") {
      auto it = players_.find(stream_id);
      if (it == players_.end()) {
        result->Success();
      } else {
        it->second->Drain(std::move(result));
      }
      return;
    }
    if (method == "setVolume") {
      if (auto it = players_.find(stream_id); it != players_.end()) {
        it->second->SetVolume(MapDouble(map, "volume", 1.0));
      }
      result->Success();
      return;
    }
    if (method == "setSpeed") {
      if (auto it = players_.find(stream_id); it != players_.end()) {
        it->second->SetSpeed(MapDouble(map, "speed", 1.0));
      }
      result->Success();
      return;
    }
    if (method == "pause") {
      if (auto it = players_.find(stream_id); it != players_.end()) {
        it->second->Pause();
      }
      result->Success();
      return;
    }
    if (method == "resume") {
      if (auto it = players_.find(stream_id); it != players_.end()) {
        it->second->Resume();
      }
      result->Success();
      return;
    }
    if (method == "stop") {
      if (Lookup(map, "streamId") == nullptr) {
        Shutdown();
      } else if (auto it = players_.find(stream_id); it != players_.end()) {
        it->second->Stop();
        players_.erase(it);
      }
      result->Success();
      return;
    }
    result->NotImplemented();
  }

  flutter::FlutterEngine* engine_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::unordered_map<std::string, std::unique_ptr<StreamAudioPlayer>> players_;
};

std::unique_ptr<MicChannel> g_mic;
std::unique_ptr<StreamAudioHub> g_stream_audio;

}  // namespace

void RegisterVoiceAudioChannels(flutter::FlutterEngine* engine) {
  if (!g_mic) {
    g_mic = std::make_unique<MicChannel>(engine);
    g_mic->Register();
  }
  if (!g_stream_audio) {
    g_stream_audio = std::make_unique<StreamAudioHub>(engine);
  }
}

void ShutdownVoiceAudioChannels() {
  if (g_mic) {
    g_mic->Shutdown();
    g_mic.reset();
  }
  if (g_stream_audio) {
    g_stream_audio->Shutdown();
    g_stream_audio.reset();
  }
}
