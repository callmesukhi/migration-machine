class MigrationMachine < Formula
  desc "Move your Mac setup to a new machine without Migration Assistant"
  homepage "https://migration-machine.callmesukhi.com"
  url "https://github.com/callmesukhi/migration-machine/releases/download/v0.8.0/migration-machine-v0.8.0.tar.gz"
  sha256 "846728f08bfdb5d16422fb880e2b76d3bd787fec9695185ffdf4fdc036e261f0"
  license "MIT"

  head do
    url "https://github.com/callmesukhi/migration-machine.git", branch: "main"
    depends_on "go" => :build
  end

  depends_on :macos

  # The tool is plain bash: stage it under libexec and put a thin launcher on PATH
  # so `migrate` resolves its own lib/, steps/, manifests/. `migrate send` and
  # `receive` also need the transfer helper, bin/mm-link. A release asset
  # (v0.2.0 and later) ships it prebuilt for Apple silicon and Intel; a --HEAD
  # install builds it from link/ with Go.
  def install
    libexec.install "migrate", "lib", "steps", "manifests", "docs"
    if File.exist?("bin/mm-link")
      (libexec/"bin").install "bin/mm-link"
    elsif build.head?
      ENV["CGO_ENABLED"] = "0"
      cd "link" do
        system "go", "build", "-trimpath", "-ldflags", "-s -w -X main.version=HEAD",
               "-o", libexec/"bin/mm-link", "."
      end
    end
    (bin/"migrate").write <<~SH
      #!/bin/bash
      exec /bin/bash "#{libexec}/migrate" "$@"
    SH
    chmod 0755, bin/"migrate"
  end

  def caveats
    <<~EOS
      The guided GUI setup uses swiftDialog, which is a separate cask:
        brew install --cask swiftdialog

      Then start the wizard:
        migrate wizard
    EOS
  end

  test do
    assert_match "migration-machine", shell_output("#{bin}/migrate version")
    if (libexec/"bin/mm-link").exist?
      assert_match "protocol", shell_output("#{libexec}/bin/mm-link version")
    end
  end
end
