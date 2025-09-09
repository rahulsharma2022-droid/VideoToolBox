#pragma once

#include <chrono>

inline int64_t now_host_time_ns() {
  using namespace std::chrono;
  return duration_cast<nanoseconds>(steady_clock::now().time_since_epoch()).count();
}

