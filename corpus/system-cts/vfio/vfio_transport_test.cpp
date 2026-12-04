// Copyright (c) 2026 Advanced Micro Devices, Inc.
// SPDX-License-Identifier: MIT

#include "vfio_user_client.h"

#include <gtest/gtest.h>

#include <fcntl.h>
#include <linux/pci_regs.h>
#include <linux/vfio.h>
#include <poll.h>
#include <signal.h>
#include <sys/eventfd.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#include <array>
#include <cerrno>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <memory>
#include <span>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

using namespace std::chrono_literals;
using rocjitsu::test::VfioUserClient;
namespace fs = std::filesystem;

fs::path cli;
fs::path manifest;
fs::path compact_config;
fs::path minimum_bar_config;

class FileDescriptor {
public:
  explicit FileDescriptor(int fd) : fd_(fd) {}
  ~FileDescriptor() {
    if (fd_ >= 0)
      ::close(fd_);
  }
  FileDescriptor(const FileDescriptor &) = delete;
  FileDescriptor &operator=(const FileDescriptor &) = delete;
  int get() const { return fd_; }

private:
  int fd_;
};

bool is_readable(int fd, int timeout_ms) {
  pollfd poll_fd{fd, POLLIN, 0};
  return ::poll(&poll_fd, 1, timeout_ms) == 1 && (poll_fd.revents & (POLLIN | POLLHUP));
}

// Behave like the launcher: the inherited descriptor signals exactly one node-ready
// byte after all the AF_UNIX endpoints listen, then closes. Every child has a
// bounded wait and is reaped even if a fatal test assertion returns early.
class VfioCli : public testing::Test {
protected:
  void SetUp() override {
    char name[] = "/tmp/rj-vfio-cts-XXXXXX";
    ASSERT_NE(::mkdtemp(name), nullptr) << std::strerror(errno);
    directory = name;
  }

  void TearDown() override {
    if (child_ > 0) {
      ::kill(child_, SIGKILL);
      while (::waitpid(child_, nullptr, 0) < 0 && errno == EINTR) {
      }
    }
    if (!directory.empty()) {
      fs::remove_all(directory);
    }
  }

  fs::path socket_path(unsigned ordinal) const {
    return directory / ("gpu" + std::to_string(ordinal) + ".sock");
  }

  void start(unsigned count, bool selected_node = false, bool expect_ready = true) {
    std::vector<std::string> args{cli, "--config", selected_node ? manifest : local_config};
    if (selected_node) {
      args.insert(args.end(), {"--node", "node0"});
    } else {
      args.insert(args.end(), {"--gpus-per-node", std::to_string(count)});
    }
    for (unsigned i = 0; i < count; ++i) {
      args.insert(args.end(), {"--vfio-socket",
                               unlinked_cwd.empty() ? socket_path(i) : socket_path(i).filename()});
    }
    int pipe_fds[2];
    ASSERT_EQ(::pipe(pipe_fds), 0);
    FileDescriptor ready_read(pipe_fds[0]);
    args.insert(args.end(), {"--vfio-ready-fd", std::to_string(pipe_fds[1])});
    std::vector<char *> argv;
    for (auto &arg : args) {
      argv.push_back(arg.data());
    }
    argv.push_back(nullptr);
    {
      FileDescriptor ready_write(pipe_fds[1]);
      child_ = ::fork();
      ASSERT_NE(child_, -1) << std::strerror(errno);
      if (child_ == 0) {
        ::close(ready_read.get());
        if (!unlinked_cwd.empty() &&
            (::chdir(unlinked_cwd.c_str()) < 0 || ::rmdir(unlinked_cwd.c_str()) < 0)) {
          ::_exit(125);
        }
        if (::setenv("ROCJITSU_RUNTIME_DIR", directory.c_str(), 1) < 0) {
          ::_exit(125);
        }
        ::execv(cli.c_str(), argv.data());
        std::perror("execv rocjitsu");
        ::_exit(126);
      }
    }
    ASSERT_TRUE(is_readable(ready_read.get(), 30000)) << "no readiness response";
    uint8_t bytes[2]{};
    if (!expect_ready) {
      ASSERT_EQ(::read(ready_read.get(), bytes, sizeof(bytes)), 0) << "unexpected ready byte";
      return;
    }
    ASSERT_EQ(::read(ready_read.get(), bytes, sizeof(bytes)), 1);
    ASSERT_EQ(bytes[0], 1);
    ASSERT_TRUE(is_readable(ready_read.get(), 2000));
    ASSERT_EQ(::read(ready_read.get(), bytes, sizeof(bytes)), 0);
    for (unsigned i = 0; i < count; ++i) {
      ASSERT_TRUE(fs::is_socket(socket_path(i))) << socket_path(i);
    }
  }

  void expect_exit(int expected_status) {
    int status;
    const auto limit = std::chrono::steady_clock::now() + 15s;
    while (std::chrono::steady_clock::now() < limit) {
      const auto waited = ::waitpid(child_, &status, WNOHANG);
      ASSERT_GE(waited, 0) << std::strerror(errno);
      if (waited == child_) {
        child_ = -1;
        ASSERT_TRUE(WIFEXITED(status)) << "wait status " << status;
        EXPECT_EQ(WEXITSTATUS(status), expected_status);
        return;
      }
      std::this_thread::sleep_for(10ms);
    }
    FAIL() << "VFIO server did not exit within 15 seconds";
  }

  void stop(int signal = SIGTERM) {
    ASSERT_EQ(::kill(child_, signal), 0);
    ASSERT_NO_FATAL_FAILURE(expect_exit(0));
  }

  void expect_running() {
    int status;
    const pid_t waited = ::waitpid(child_, &status, WNOHANG);
    if (waited == child_) {
      child_ = -1;
    }
    ASSERT_EQ(waited, 0) << "server exited before the launcher requested shutdown";
  }

  void expect_launcher_owns_shutdown() {
    // This exceeds the VFIO server's five-second partial-disconnect grace.
    std::this_thread::sleep_for(5500ms);
    ASSERT_NO_FATAL_FAILURE(expect_running());
    ASSERT_NO_FATAL_FAILURE(stop());
  }

  fs::path local_config = compact_config;
  fs::path directory;
  fs::path unlinked_cwd;

private:
  pid_t child_ = -1;
};

template <typename T>
bool read_value(VfioUserClient &client, uint32_t region, uint64_t offset, T &value) {
  return client.region_read(region, offset, std::as_writable_bytes(std::span(&value, 1)));
}

template <typename T>
bool write_value(VfioUserClient &client, uint32_t region, uint64_t offset, T value) {
  return client.region_write(region, offset, std::as_bytes(std::span(&value, 1)));
}

template <typename T>
T config_field(const std::array<std::byte, PCI_CFG_SPACE_SIZE> &config, unsigned offset) {
  T result{};
  std::memcpy(&result, &config.at(offset), sizeof(result));
  return result;
}

TEST_F(VfioCli, EnumeratesTheGfx1250EndpointAndItsMsixRegions) {
  ASSERT_NO_FATAL_FAILURE(start(1));
  VfioUserClient client;
  ASSERT_TRUE(client.connect(socket_path(0)));
  uint32_t regions, interrupts;
  ASSERT_TRUE(client.device_info(regions, interrupts));
  EXPECT_EQ(regions, VFIO_PCI_VGA_REGION_INDEX + 1u);
  EXPECT_EQ(interrupts, VFIO_PCI_NUM_IRQS);
  uint32_t vectors, flags;
  ASSERT_TRUE(client.irq_info(VFIO_PCI_MSIX_IRQ_INDEX, vectors, &flags));
  ASSERT_EQ(vectors, 1u);
  EXPECT_NE(flags & VFIO_IRQ_INFO_EVENTFD, 0u);
  uint32_t pins;
  ASSERT_TRUE(client.irq_info(VFIO_PCI_INTX_IRQ_INDEX, pins));
  EXPECT_EQ(pins, 0u);

  std::array<std::byte, PCI_CFG_SPACE_SIZE> config{};
  ASSERT_TRUE(client.region_read(VFIO_PCI_CONFIG_REGION_INDEX, 0, config));
  EXPECT_EQ(config_field<uint16_t>(config, PCI_VENDOR_ID), 0x1002);
  EXPECT_EQ(config_field<uint16_t>(config, PCI_DEVICE_ID), 0x75c1);
  EXPECT_EQ(config_field<uint32_t>(config, PCI_REVISION_ID), 0x12000002u);
  EXPECT_EQ(config_field<uint8_t>(config, PCI_INTERRUPT_PIN), 0);
  ASSERT_NE(config_field<uint16_t>(config, PCI_STATUS) & PCI_STATUS_CAP_LIST, 0);
  // Walk the guest-visible linked list. Bound and align every successor so a
  // malformed cycle or offset fails this check without indexing out of bounds.
  std::array<bool, PCI_CFG_SPACE_SIZE> seen{};
  unsigned msix = 0, pcie = 0;
  for (unsigned cap = config_field<uint8_t>(config, PCI_CAPABILITY_LIST); cap;) {
    ASSERT_GE(cap, 0x40u);
    ASSERT_LE(cap, PCI_CFG_SPACE_SIZE - 4u);
    ASSERT_EQ(cap % 4, 0u);
    ASSERT_FALSE(seen[cap]);
    seen[cap] = true;
    const auto type = config_field<uint8_t>(config, cap);
    if (type == PCI_CAP_ID_EXP)
      pcie = cap;
    if (type == PCI_CAP_ID_MSIX)
      msix = cap;
    cap = config_field<uint8_t>(config, cap + PCI_CAP_LIST_NEXT);
  }
  ASSERT_NE(pcie, 0u);
  ASSERT_LE(pcie + PCI_EXP_LNKCAP2 + sizeof(uint32_t), config.size());
  const auto express = config_field<uint16_t>(config, pcie + PCI_EXP_FLAGS);
  EXPECT_EQ(express & PCI_EXP_FLAGS_VERS, 2);
  EXPECT_EQ((express & PCI_EXP_FLAGS_TYPE) >> 4, PCI_EXP_TYPE_ENDPOINT);
  const auto link = config_field<uint32_t>(config, pcie + PCI_EXP_LNKCAP);
  EXPECT_EQ(link & PCI_EXP_LNKCAP_SLS, 5u);
  EXPECT_EQ((link & PCI_EXP_LNKCAP_MLW) >> 4, 16u);
  const auto status = config_field<uint16_t>(config, pcie + PCI_EXP_LNKSTA);
  EXPECT_EQ(status & PCI_EXP_LNKSTA_CLS, 1);
  EXPECT_EQ((status & PCI_EXP_LNKSTA_NLW) >> 4, 1);
  EXPECT_EQ(config_field<uint32_t>(config, pcie + PCI_EXP_LNKCAP2) & 0xfeu, 0x3eu);
  EXPECT_EQ(config_field<uint32_t>(config, pcie + PCI_EXP_DEVCAP2) &
                (PCI_EXP_DEVCAP2_ATOMIC_COMP32 | PCI_EXP_DEVCAP2_ATOMIC_COMP64),
            0u);
  ASSERT_NE(msix, 0u);
  ASSERT_LE(msix + PCI_MSIX_PBA + sizeof(uint32_t), config.size());
  EXPECT_EQ((config_field<uint16_t>(config, msix + PCI_MSIX_FLAGS) & PCI_MSIX_FLAGS_QSIZE) + 1u,
            vectors);
  const auto table = config_field<uint32_t>(config, msix + PCI_MSIX_TABLE);
  const auto pending = config_field<uint32_t>(config, msix + PCI_MSIX_PBA);
  ASSERT_EQ(table, 4u);
  EXPECT_EQ(pending, 4096u | 4u);
  uint64_t size;
  ASSERT_TRUE(client.region_info(VFIO_PCI_BAR4_REGION_INDEX, size, flags));
  EXPECT_EQ(size, 8192u);
  ASSERT_TRUE(client.region_info(VFIO_PCI_BAR0_REGION_INDEX, size, flags));
  EXPECT_EQ(size, 16u << 20);
  EXPECT_EQ(flags & (VFIO_REGION_INFO_FLAG_READ | VFIO_REGION_INFO_FLAG_WRITE),
            VFIO_REGION_INFO_FLAG_READ | VFIO_REGION_INFO_FLAG_WRITE);
  uint32_t value;
  ASSERT_FALSE(read_value(client, VFIO_PCI_BAR0_REGION_INDEX, size, value));
  ASSERT_TRUE(client.last_reply_was_error());
  ASSERT_TRUE(write_value(client, VFIO_PCI_BAR0_REGION_INDEX, 0x9000, 0x5a1250u));
  ASSERT_TRUE(read_value(client, VFIO_PCI_BAR0_REGION_INDEX, 0x9000, value));
  EXPECT_EQ(value, 0x5a1250u);
  const auto address = (table & PCI_MSIX_TABLE_OFFSET) + PCI_MSIX_ENTRY_LOWER_ADDR;
  ASSERT_TRUE(write_value(client, VFIO_PCI_BAR4_REGION_INDEX, address, 0xfee01000u));
  ASSERT_TRUE(read_value(client, VFIO_PCI_BAR4_REGION_INDEX, address, value));
  ASSERT_EQ(value, 0xfee01000u);
  ASSERT_TRUE(client.device_reset());
  ASSERT_TRUE(read_value(client, VFIO_PCI_BAR4_REGION_INDEX, address, value));
  EXPECT_EQ(value, 0u);
  ASSERT_TRUE(read_value(client, VFIO_PCI_CONFIG_REGION_INDEX, 0, value));
  EXPECT_EQ(value, 0x75c11002u);
  ASSERT_NO_FATAL_FAILURE(stop());
  EXPECT_FALSE(fs::exists(socket_path(0)));
}

TEST_F(VfioCli, RealizesTheMinimumVramAndDoorbellBars) {
  local_config = minimum_bar_config;
  ASSERT_NO_FATAL_FAILURE(start(1));
  VfioUserClient client;
  ASSERT_TRUE(client.connect(socket_path(0)));
  for (const auto bar : {VFIO_PCI_BAR0_REGION_INDEX, VFIO_PCI_BAR2_REGION_INDEX}) {
    SCOPED_TRACE(bar);
    uint64_t size;
    uint32_t flags;
    ASSERT_TRUE(client.region_info(bar, size, flags));
    EXPECT_EQ(size, 16u);
    EXPECT_EQ(flags & (VFIO_REGION_INFO_FLAG_READ | VFIO_REGION_INFO_FLAG_WRITE),
              VFIO_REGION_INFO_FLAG_READ | VFIO_REGION_INFO_FLAG_WRITE);
  }
  ASSERT_NO_FATAL_FAILURE(stop());
}

TEST_F(VfioCli, KeepsTheLauncherInControlAfterItsOnlyMappableClientDisconnects) {
  ASSERT_NO_FATAL_FAILURE(start(1));
  {
    VfioUserClient first;
    ASSERT_TRUE(first.connect(socket_path(0)));
    uint64_t size;
    uint32_t flags;
    ASSERT_TRUE(first.region_info(VFIO_PCI_BAR0_REGION_INDEX, size, flags));
    ASSERT_NE(flags & VFIO_REGION_INFO_FLAG_MMAP, 0u);
  }
  const auto deadline = std::chrono::steady_clock::now() + 5500ms;
  // The listening socket can still accept a connection into its backlog.
  // A second VMM must be unable to negotiate a protocol session on it.
  VfioUserClient replacement;
  EXPECT_FALSE(replacement.connect(socket_path(0)));
  // Even an immediate rejection must leave time to observe an early server exit.
  std::this_thread::sleep_until(deadline);
  ASSERT_NO_FATAL_FAILURE(expect_running());
  ASSERT_NO_FATAL_FAILURE(stop());
  EXPECT_FALSE(fs::exists(socket_path(0)));
}

// SDMA v7.1 queue 0 and OSSSYS 7.0 IH ring 0 as programmed by
// sdma_v7_1_gfx_resume_instance() and ih_v7_0_enable_ring() in amdgpu.
// The SDMA ring is fetched through VMID-0 GART. Its trap emits a 32-byte IV into
// the fd-backed bus address and rings the vector armed through VFIO-user.
TEST_F(VfioCli, DeliversSdmaTrapsToTheCurrentIrqFdAndDmaMapping) {
  ASSERT_NO_FATAL_FAILURE(start(1));
  VfioUserClient client;
  ASSERT_TRUE(client.connect(socket_path(0)));
  constexpr uint64_t ram_iova = 0x900000000;
  constexpr uint32_t page = 4096;
  constexpr uint64_t sdma_ring = 0x100000000;
  constexpr uint32_t page_table = 0x10000;
  constexpr uint64_t sdma_iova = ram_iova + 2 * page;
  constexpr uint32_t sdma_rptr = 0x41000;
  constexpr uint32_t queue = (0x1260 + 0x200) * 4;
  constexpr uint32_t doorbell = 0x800;
  constexpr uint32_t register_bar = VFIO_PCI_BAR5_REGION_INDEX;
  FileDescriptor ram(::memfd_create("ih-ring", MFD_CLOEXEC));
  FileDescriptor replacement(::memfd_create("ih-rebound", MFD_CLOEXEC));
  for (auto fd : {ram.get(), replacement.get()}) {
    ASSERT_GE(fd, 0);
    ASSERT_EQ(::ftruncate(fd, 3 * page), 0);
  }
  // QEMU's memfd offset can differ from the advertised DMA address. Leave
  // the first page as a guard and the third for the hardware's WPTR writeback.
  ASSERT_TRUE(client.dma_map(ram_iova, 2 * page, ram.get(), page));
  ASSERT_TRUE(write_value(client, register_bar, 0x448c, uint32_t(ram_iova >> 8)));
  ASSERT_TRUE(write_value(client, register_bar, 0x4490, uint32_t(ram_iova >> 40)));
  ASSERT_TRUE(write_value(client, register_bar, 0x4498, uint32_t(ram_iova + page)));
  ASSERT_TRUE(write_value(client, register_bar, 0x4494, uint32_t((ram_iova + page) >> 32)));
  ASSERT_TRUE(write_value(client, register_bar, 0x4480, (2u << 28) | (1u << 17) | (10u << 1) | 1u));
  FileDescriptor commands(::memfd_create("sdma-ring", MFD_CLOEXEC));
  ASSERT_GE(commands.get(), 0);
  ASSERT_EQ(::ftruncate(commands.get(), page), 0);
  ASSERT_TRUE(client.dma_map(sdma_iova, page, commands.get(), 0, false));
  // gfxhub_v12_1_gart_enable() installs system-memory PTEs in VRAM before
  // publishing VMID 0's aperture with a VM_INVALIDATE_ENG17_REQ.
  const auto gc = [](uint32_t reg) { return (0x1260 + reg) * 4; };
  ASSERT_TRUE(write_value(client, register_bar, gc(0x169f), page_table));
  ASSERT_TRUE(write_value(client, register_bar, gc(0x16a0), 0u));
  ASSERT_TRUE(write_value(client, register_bar, gc(0x16bf), uint32_t(sdma_ring >> 12)));
  ASSERT_TRUE(write_value(client, register_bar, gc(0x16c0), uint32_t(sdma_ring >> 44)));
  ASSERT_TRUE(write_value(client, register_bar, gc(0x16df), uint32_t(sdma_ring >> 12)));
  ASSERT_TRUE(write_value(client, register_bar, gc(0x16e0), uint32_t(sdma_ring >> 44)));
  constexpr uint64_t system_pte_flags = (uint64_t{1} << 63) | 0x63;
  ASSERT_TRUE(
      write_value(client, VFIO_PCI_BAR0_REGION_INDEX, page_table, sdma_iova | system_pte_flags));
  ASSERT_TRUE(write_value(client, register_bar, gc(0x1657 + 17), 1u));
  ASSERT_TRUE(write_value(client, register_bar, queue + 1 * 4, uint32_t(sdma_ring >> 8)));
  ASSERT_TRUE(write_value(client, register_bar, queue + 2 * 4, 0u));
  ASSERT_TRUE(write_value(client, register_bar, queue + 7 * 4, sdma_rptr));
  ASSERT_TRUE(write_value(client, register_bar, queue + 8 * 4, 0u));
  ASSERT_TRUE(write_value(client, register_bar, queue + 15 * 4, 1u << 28));
  ASSERT_TRUE(write_value(client, register_bar, queue + 17 * 4, doorbell));
  ASSERT_TRUE(write_value(client, register_bar, queue, (10u << 1) | 0x1001u));

  FileDescriptor first(::eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC));
  FileDescriptor second(::eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC));
  ASSERT_GE(first.get(), 0);
  ASSERT_GE(second.get(), 0);
  const auto submit = [&](unsigned index, int backing, int event) {
    SCOPED_TRACE(index);
    const uint32_t context = 0xcaa0u + index;
    const std::array<uint32_t, 2> trap{6u, context};
    ASSERT_EQ(::pwrite(commands.get(), trap.data(), sizeof(trap), index * sizeof(trap)),
              ssize_t(sizeof(trap)));
    ASSERT_TRUE(write_value(client, VFIO_PCI_BAR2_REGION_INDEX, doorbell,
                            uint32_t((index + 1) * sizeof(trap))));
    if (event >= 0) {
      ASSERT_TRUE(is_readable(event, 5000)) << "no SDMA trap IRQ";
      eventfd_t value;
      ASSERT_EQ(::eventfd_read(event, &value), 0);
      EXPECT_EQ(value, 1u);
    }
    uint32_t wptr = 0;
    const auto deadline = std::chrono::steady_clock::now() + 5s;
    do {
      ASSERT_EQ(::pread(backing, &wptr, sizeof(wptr), 2 * page), ssize_t(sizeof(wptr)));
      if (wptr == (index + 1) * 32)
        break;
      std::this_thread::sleep_for(1ms);
    } while (std::chrono::steady_clock::now() < deadline);
    ASSERT_EQ(wptr, (index + 1) * 32);
    std::array<uint32_t, 8> iv{};
    ASSERT_EQ(::pread(backing, iv.data(), sizeof(iv), page + index * sizeof(iv)),
              ssize_t(sizeof(iv)));
    EXPECT_EQ(iv[0] & 0xffffu, 0x310au); // SDMA client and trap source
    EXPECT_EQ(iv[4], context);
    uint32_t guard = 0xffffffff;
    ASSERT_EQ(::pread(backing, &guard, sizeof(guard), 0), ssize_t(sizeof(guard)));
    EXPECT_EQ(guard, 0u);
    EXPECT_FALSE(is_readable(first.get(), 0));
    EXPECT_FALSE(is_readable(second.get(), 0));
  };

  ASSERT_TRUE(client.arm_irq(VFIO_PCI_MSIX_IRQ_INDEX, -1));
  ASSERT_TRUE(client.arm_irq(VFIO_PCI_MSIX_IRQ_INDEX, first.get()));
  ASSERT_NO_FATAL_FAILURE(submit(0, ram.get(), first.get()));
  ASSERT_TRUE(client.arm_irq(VFIO_PCI_MSIX_IRQ_INDEX, second.get()));
  ASSERT_NO_FATAL_FAILURE(submit(1, ram.get(), second.get()));

  ASSERT_TRUE(client.dma_unmap(ram_iova, 2 * page));
  ASSERT_TRUE(client.dma_map(ram_iova, 2 * page, replacement.get(), page));
  ASSERT_TRUE(client.disable_irqs(VFIO_PCI_MSIX_IRQ_INDEX));
  ASSERT_TRUE(client.arm_irq(VFIO_PCI_MSIX_IRQ_INDEX, first.get()));
  ASSERT_NO_FATAL_FAILURE(submit(2, replacement.get(), first.get()));
  ASSERT_TRUE(client.disable_irqs(VFIO_PCI_MSIX_IRQ_INDEX));
  ASSERT_NO_FATAL_FAILURE(submit(3, replacement.get(), -1));
  // A temporarily disconnected notification fd cannot fault the GPU queue.
  // The first packet after rearming must retire on that same ring.
  ASSERT_TRUE(client.arm_irq(VFIO_PCI_MSIX_IRQ_INDEX, second.get()));
  ASSERT_NO_FATAL_FAILURE(submit(4, replacement.get(), second.get()));
  uint32_t old_wptr;
  ASSERT_EQ(::pread(ram.get(), &old_wptr, sizeof(old_wptr), 2 * page), ssize_t(sizeof(old_wptr)));
  EXPECT_EQ(old_wptr, 64u) << "GPU wrote a revoked DMA mapping";
  ASSERT_TRUE(client.dma_unmap(ram_iova, 2 * page));
  ASSERT_NO_FATAL_FAILURE(stop());
}

class VfioGroup : public VfioCli {
protected:
  void exercise(unsigned count, bool selected = false, bool leave_one_unattached = false) {
    ASSERT_NO_FATAL_FAILURE(start(count, selected));
    for (unsigned i = 0; i < count - leave_one_unattached; ++i) {
      auto client = std::make_unique<VfioUserClient>();
      ASSERT_TRUE(client->connect(socket_path(i)));
      uint32_t id;
      ASSERT_TRUE(read_value(*client, VFIO_PCI_CONFIG_REGION_INDEX, 0, id));
      EXPECT_EQ(id, 0x75c11002u);
      clients.push_back(std::move(client));
    }
    // BAR5 MM_INDEX is per function, even when all PCI IDs are identical.
    for (unsigned i = 0; i < clients.size(); ++i) {
      ASSERT_TRUE(write_value(*clients[i], VFIO_PCI_BAR5_REGION_INDEX, 0, 0x5a125000u + i));
    }
    for (unsigned i = 0; i < clients.size(); ++i) {
      uint32_t value;
      ASSERT_TRUE(read_value(*clients[i], VFIO_PCI_BAR5_REGION_INDEX, 0, value));
      EXPECT_EQ(value, 0x5a125000u + i);
    }
  }

  void check_closed(unsigned count) const {
    for (unsigned i = 0; i < count; ++i) {
      EXPECT_FALSE(fs::exists(socket_path(i))) << socket_path(i);
    }
  }

  void disconnect_all(unsigned count) {
    ASSERT_NO_FATAL_FAILURE(exercise(count));
    for (auto &client : clients) {
      client.reset();
      std::this_thread::sleep_for(50ms);
    }
    ASSERT_NO_FATAL_FAILURE(expect_launcher_owns_shutdown());
    check_closed(count);
  }

  std::vector<std::unique_ptr<VfioUserClient>> clients;
};

TEST_F(VfioGroup, ServesIndependentFunctionsOnTheSelectedNode) {
  ASSERT_NO_FATAL_FAILURE(exercise(2, true));
  ASSERT_NO_FATAL_FAILURE(stop());
  check_closed(2);
}
TEST_F(VfioGroup, ServesFourIndependentFunctionsUntilInterrupt) {
  ASSERT_NO_FATAL_FAILURE(exercise(4));
  ASSERT_NO_FATAL_FAILURE(stop(SIGINT));
  check_closed(4);
}
TEST_F(VfioGroup, FailsWhenOnlyOneAttachedFunctionDisconnects) {
  ASSERT_NO_FATAL_FAILURE(exercise(2));
  clients.back().reset();
  ASSERT_NO_FATAL_FAILURE(expect_exit(1));
  check_closed(2);
}
TEST_F(VfioGroup, FailsWhenOtherFunctionNeverAttaches) {
  ASSERT_NO_FATAL_FAILURE(exercise(2, false, true));
  clients.clear();
  ASSERT_NO_FATAL_FAILURE(expect_exit(1));
  check_closed(2);
}
TEST_F(VfioGroup, WaitsForLauncherAfterTwoFunctionsDisconnect) { disconnect_all(2); }
TEST_F(VfioGroup, WaitsForLauncherAfterFourFunctionsDisconnect) { disconnect_all(4); }

TEST_F(VfioCli, RejectsRelativeSocketWhenWorkingDirectoryHasDisappeared) {
  unlinked_cwd = directory / "unlinked";
  ASSERT_TRUE(fs::create_directory(unlinked_cwd));
  ASSERT_NO_FATAL_FAILURE(start(1, false, false));
  ASSERT_NO_FATAL_FAILURE(expect_exit(1));
}

TEST_F(VfioCli, FailsBeforeReadinessWhenFirstSocketCannotBind) {
  ASSERT_TRUE(fs::create_directory(socket_path(0)));
  ASSERT_NO_FATAL_FAILURE(start(1, false, false));
  ASSERT_NO_FATAL_FAILURE(expect_exit(1));
  EXPECT_TRUE(fs::is_directory(socket_path(0)));
}
TEST_F(VfioCli, CleansFirstListenerWhenSecondCannotBind) {
  ASSERT_TRUE(fs::create_directory(socket_path(1)));
  ASSERT_NO_FATAL_FAILURE(start(2, false, false));
  ASSERT_NO_FATAL_FAILURE(expect_exit(1));
  EXPECT_FALSE(fs::exists(socket_path(0)));
  EXPECT_TRUE(fs::is_directory(socket_path(1)));
}

} // namespace

int main(int argc, char **argv) {
  testing::InitGoogleTest(&argc, argv);
  if (argc != 5) {
    std::fprintf(stderr, "usage: %s ROCJITSU NODE_MANIFEST SINGLE_GPU_CONFIG MINIMUM_BAR_CONFIG\n",
                 argv[0]);
    return 2;
  }
  cli = fs::absolute(argv[1]);
  manifest = fs::absolute(argv[2]);
  compact_config = fs::absolute(argv[3]);
  minimum_bar_config = fs::absolute(argv[4]);
  return RUN_ALL_TESTS();
}
