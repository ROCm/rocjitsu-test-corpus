#include "runner.hpp"

namespace {
constexpr const char *checkpoints[] = {
#include "../checkpoints.inc"
#include "../dot_checkpoints.inc"
};
} // namespace

int main(int argc, char **argv) {
  return guitar_hero::run(argc, argv,
                          {"guitar_hero_rdna1_wave32", "gfx1012",
                           "guitar_hero_gfx1012.hsaco", checkpoints,
                           std::size(checkpoints)});
}
