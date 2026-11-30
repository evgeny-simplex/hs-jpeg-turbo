module SandboxTest where

import Codec.Compression.Zlib qualified as Z
import Codec.Picture (DynamicImage(..), Image(..), Pixel8, PixelRGB8(..), PixelRGBA8(..), generateImage, pixelAt)
import Codec.Picture qualified as JP
import Codec.Picture.JPEGTurbo (encodeRGB)
import Codec.Picture.Jpg (encodeDirectJpegAtQualityWithMetadata)
import Codec.Picture.Sandbox
import Codec.Picture.Spng qualified as Spng
import Control.Concurrent (forkIO)
import Control.Concurrent.MVar (newEmptyMVar, putMVar, takeMVar)
import Control.Exception (bracket, finally)
import Control.Monad (forM, forM_, replicateM, void)
import Crypto.Hash.MD5 qualified as MD5
import Data.Bifunctor (bimap)
import Data.Bits (complement, shiftL, shiftR, testBit, xor, (.&.), (.|.))
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Builder qualified as BB
import Data.ByteString.Char8 qualified as BC
import Data.ByteString.Internal qualified as BI
import Data.ByteString.Lazy qualified as BL
import Data.Char (isDigit)
import Data.Either (isLeft, isRight)
import Data.List (isSuffixOf, nub, sort, transpose)
import Data.Vector.Storable qualified as V
import Data.Word (Word32, Word64, Word8)
import Foreign (Ptr, alloca, castPtr, free, nullPtr, peek, with)
import Foreign.C.Types (CUChar, CULong)
import GHC.Clock (getMonotonicTimeNSec)
import System.Directory (listDirectory)
import System.Environment (getEnv)
import System.FilePath (takeBaseName, (</>))
import Test.Tasty.HUnit (assertBool, assertEqual, assertFailure, (@?=))
import TurboJPEG2 qualified as TJ2

type Samples = (String, Int, Int, V.Vector Word8)

unit_jpegMetadata :: IO ()
unit_jpegMetadata = do
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  profile <- B.readFile $ jpegDir </> "test3.icc"
  let (part1, part2) = B.splitAt (B.length profile `div` 2) profile
      tiff = "MM\0*\0\0\0\8" <> B.replicate 6 0
      icc n part = (0xE2, "ICC_PROFILE\0" <> B.pack [n, 2] <> part)
      app0End = 4 + fromIntegral (B.index jpeg 4) * 256 + fromIntegral (B.index jpeg 5)
      segment (marker, body) = let len = B.length body + 2 in B.pack [0xFF, marker, fromIntegral (len `shiftR` 8), fromIntegral len] <> body
      metadata segments = fmap snd <$> sandboxedWith defaultLimits Right (B.take app0End jpeg <> foldMap segment segments <> B.drop app0End jpeg)
  metadata [(0xE1, "Exif\0\0" <> tiff), icc 2 part2, icc 1 part1] >>= (@?= Right (Metadata (Just profile) (Just tiff)))
  metadata [icc 1 part1] >>= (@?= Right (Metadata Nothing Nothing))
  metadata [] >>= (@?= Right (Metadata Nothing Nothing))

unit_jpegSameAsJuicyPixels :: IO ()
unit_jpegSameAsJuicyPixels = do
  let grey = generateImage (\x y -> fromIntegral (x * 3 + y * 5)) 37 23 :: Image Pixel8
      jpeg = BL.toStrict $ encodeDirectJpegAtQualityWithMetadata 90 mempty grey
  Right (ImageY8 expected) <- pure $ JP.decodeJpeg jpeg
  Right (ImageY8 actual, _) <- sandboxedWith defaultLimits Right jpeg
  (imageWidth actual, imageHeight actual) @?= (37, 23)
  assertBool "decoded sample differs by more than 3" $ V.and $ V.zipWith (\a b -> abs (fromIntegral a - fromIntegral b :: Int) <= 3) (imageData actual) (imageData expected)

unit_jpegScales :: IO ()
unit_jpegScales = forM_ [(37, 23), (1001, 999), (65500, 1)] \(w, h) -> do
  jpeg <- encodeRGB 100 Nothing (generateImage (\_ _ -> PixelRGB8 200 100 50) w h)
  forM_ [1, 2, 4, 8] \d -> do
    let size = ((w + d - 1) `div` d, (h + d - 1) `div` d)
    sandboxedWith defaultLimits (const $ Right size) jpeg >>= \case
      Right (ImageRGB8 Image {imageWidth, imageHeight, imageData}, _) -> do
        (imageWidth, imageHeight) @?= size
        V.length imageData @?= imageWidth * imageHeight * 3
        assertBool "decoded colour differs by more than 2" $ and $ zipWith closeEnough (V.toList imageData) (cycle [200, 100, 50])
      _ -> assertFailure "not decoded as RGB"
  where
    closeEnough a b = abs (fromIntegral a - b :: Int) <= 2

unit_jpegUnsupported :: IO ()
unit_jpegUnsupported = do
  precision12 <- B.readFile $ jpegDir </> "testorig12.jpg"
  lossless <- cJpeg losslessJpeg
  sandboxedWith defaultLimits Right precision12 >>= (@?= Left "unsupported data precision") . void
  sandboxedWith defaultLimits Right lossless >>= (@?= Left "unsupported lossless JPEG") . void

unit_jpegTruncated :: IO ()
unit_jpegTruncated = do
  jpeg <- encodeRGB 90 Nothing $ generateImage (\x y -> PixelRGB8 (fromIntegral (x * 6)) (fromIntegral (y * 10)) (fromIntegral ((x + y) * 4))) 37 23
  let sos = markerOffset "\xFF\xDA" jpeg
      headerEnd = sos + 2 + fromIntegral (B.index jpeg (sos + 2)) * 256 + fromIntegral (B.index jpeg (sos + 3))
  forM_ [2, headerEnd, B.length jpeg `div` 2, B.length jpeg - 1] \size ->
    sandboxedWith defaultLimits Right (B.take size jpeg) >>= assertBool ("JPEG truncated to " <> show size <> " decoded") . isLeft

unit_jpegMalformed :: IO ()
unit_jpegMalformed = do
  jpeg <- encodeRGB 100 Nothing jpegImage
  let withWidth w = patch (markerOffset "\xFF\xC2" jpeg + 7) [fromIntegral (w `div` 256), fromIntegral w] jpeg
      header = decodeImage DecodeOptions {limits = defaultLimits, maxPixels = maxImagePixels, outputSize = Left . show}
  forM_ [B.empty, "not a JPEG", "\xFF\xD8\xFF\xD9", withWidth 0, withWidth 65501] \input ->
    sandboxedWith defaultLimits Right input >>= assertBool "malformed JPEG decoded" . isLeft
  sandboxedWith defaultLimits Right "\xFF\xD8\xFF\xD9" >>= (@?= Left "no image in JPEG") . void
  header (withWidth 65500) >>= (@?= Left (show $ ImageHeader JPEG 65500 23)) . void

unit_jpegMaxPixels :: IO ()
unit_jpegMaxPixels = do
  jpeg <- encodeRGB 90 Nothing jpegImage
  let decode limit = decodeImage (options defaultLimits Right) {maxPixels = limit} jpeg
  decode (37 * 23 - 1) >>= (@?= Left "image is too large") . void
  decode (37 * 23) >>= assertBool "37x23 JPEG refused at 851 pixels" . isRight

unit_jpegScanLimit :: IO ()
unit_jpegScanLimit = do
  jpeg <- cJpeg progressiveJpeg
  let (headers, scans) = B.breakSubstring sos jpeg
      (dcScan, acScan) = B.breakSubstring sos (B.drop 2 scans)
      manyScans = headers <> sos <> dcScan <> B.concat (replicate 600 (B.take (B.length acScan - 2) acScan)) <> "\xFF\xD9"
  sandboxedWith defaultLimits Right manyScans >>= (@?= Left "Progressive JPEG image has more than 500 scans") . void
  where
    sos = "\xFF\xDA"

unit_pngSameAsJuicyPixels :: IO ()
unit_pngSameAsJuicyPixels = forM_ pngSuite \(name, transparent) -> do
  png <- B.readFile $ pngDir </> name <> ".png"
  let reference = either error id $ JP.decodePng png
      expected
        | transparent = ImageRGBA8 (JP.convertRGBA8 reference)
        | otherwise = ImageRGB8 (JP.convertRGB8 reference)
  sandboxedWith defaultLimits Right png >>= assertBool name . (== Right (samples expected, Nothing)) . fmap (bimap samples iccProfile)

unit_pngSameOnEveryPlatform :: IO ()
unit_pngSameOnEveryPlatform = do
  images <- forM pngSuite \(name, _) -> B.readFile (pngDir </> name <> ".png") >>= sandboxedWith defaultLimits Right >>= either assertFailure (pure . samples . fst)
  foldl (\h (_, _, _, v) -> V.foldl' fnv1a h v) fnvOffset images @?= 512529522448376465

unit_pngScaledAsAreaAverage :: IO ()
unit_pngScaledAsAreaAverage = forM_ pngSuite \(name, _) -> do
  png <- B.readFile $ pngDir </> name <> ".png"
  Right (full, _) <- sandboxedWith defaultLimits Right png
  let (layout, fullWidth, fullHeight, pixels) = samples full
      channels = if layout == "RGBA8" then 4 else 3
  forM_ [(16, 16), (11, 7), (1, 1), (32, 5), (3, 31), (31, 32)] \size@(w, h) -> do
    Right (scaled, _) <- sandboxedWith defaultLimits (const $ Right size) png
    assertBool (name <> " at " <> show size) $ samples scaled == (layout, w, h, areaAverage channels (fullWidth, fullHeight) size pixels)

unit_pngScaledSolidColour :: IO ()
unit_pngScaledSolidColour = forM_ inputs \(input, size@(w, h), pixel) ->
  sandboxedWith defaultLimits (const $ Right size) input >>= (@?= Right ((channelsOf pixel, w, h, V.concat (replicate (w * h) (V.fromList pixel))), Nothing)) . fmap (bimap samples iccProfile)
  where
    inputs =
      [ (solid 16384 16 [200, 100, 50, 128], (4096, 4), [200, 100, 50, 128])
      , (solid 16384 16 [255, 255, 255, 255], (1, 1), [255, 255, 255, 255])
      , (solid 16 16384 [255, 255, 255, 255], (4, 4096), [255, 255, 255, 255])
      , (solid 16384 16 [200, 100, 50], (4321, 5), [200, 100, 50])
      , (solid 8641 3 [255, 255, 255], (4320, 1), [255, 255, 255])
      ]
    solid columns rows pixel = pngFile [ihdr columns rows 8 (if length pixel == 4 then 6 else 2), idat (B.concat $ replicate (fromIntegral rows) $ B.pack $ 0 : concat (replicate (fromIntegral columns) pixel)), iend]
    channelsOf pixel = if length pixel == 4 then "RGBA8" else "RGB8"

unit_pngInterlaced :: IO ()
unit_pngInterlaced = do
  names <- map takeBaseName <$> testFiles pngDir ".png"
  let suitePairs = [(name, plain) | name <- names, Just plain <- [nonInterlaced name], plain `elem` names]
      noise x y = [fromIntegral $ (x * 7919 + y * 104729 + c * 1299709) `xor` (x * y) | c <- [0 .. 3 :: Int]]
  length suitePairs @?= 33
  pairs <- forM suitePairs \(name, plain) -> (name,,) <$> B.readFile (pngDir </> name <> ".png") <*> B.readFile (pngDir </> plain <> ".png")
  forM_ (("999x333 noise", adam7Png 999 333 noise, plainPng 999 333 noise) : pairs) \(name, interlacedPng, progressivePng) ->
    forM_ [Right, \(w, h) -> Right (max 1 $ w `div` 2, max 1 $ h `div` 2), \(w, h) -> Right (min 11 w, min 7 h), const $ Right (1, 1)] \size -> do
      interlacedImage <- fmap (bimap samples iccProfile) <$> sandboxedWith defaultLimits size interlacedPng
      progressiveImage <- fmap (bimap samples iccProfile) <$> sandboxedWith defaultLimits size progressivePng
      assertBool name $ isRight interlacedImage && interlacedImage == progressiveImage
  where
    nonInterlaced = \case
      'b' : 'a' : 's' : 'i' : rest -> Just ("basn" <> rest)
      's' : a : b : 'i' : rest | all isDigit [a, b] -> Just ('s' : a : b : 'n' : rest)
      _ -> Nothing

unit_pngMalformed :: IO ()
unit_pngMalformed = do
  valid <- B.readFile $ pngDir </> "basn2c08.png"
  let generated = pngFile [ihdr 16 16 8 0, idat (B.replicate (16 * 17) 0), iend]
      (idat1, idat2) = B.splitAt 3 $ snd $ idat (B.replicate (16 * 17) 0)
      split = pngFile [ihdr 16 16 8 0, ("IDAT", idat1), ("IDAT", idat2), iend]
      errors =
        [ (pngFile [ihdr 2048 2048 8 0, idat (B.replicate 2049 0), iend], "IDAT stream too short")
        , (pngFile [ihdr 65537 65537 8 0, idat (B.replicate 2 0), iend], "image width exceeds user limit")
        , (flipByte 32 generated, "invalid chunk checksum")
        , (flipByte (B.length (pngFile [ihdr 16 16 8 0, ("IDAT", idat1)]) - 1) split, "invalid chunk checksum")
        , (flipByte (B.length generated - 13) generated, "invalid chunk checksum")
        , (B.take (B.length generated - 12) generated, "end of stream")
        , (pngFile [ihdr 16 16 8 0, iend], "invalid chunk position")
        ]
  mapM (sandboxedWith defaultLimits Right) [generated, split] >>= assertBool "valid generated PNGs" . all isRight
  forM_ errors \(input, err) -> sandboxedWith defaultLimits Right input >>= (@?= Left err) . void
  forM_ [B.take n valid | n <- [0 .. B.length valid - 5]] \input ->
    sandboxedWith defaultLimits Right input >>= assertBool ("truncated to " <> show (B.length input)) . isLeft
  forM_ [B.take n valid | n <- [B.length valid - 4 .. B.length valid - 1]] \input ->
    sandboxedWith defaultLimits Right input >>= assertBool ("IEND CRC truncated to " <> show (B.length input)) . isRight

unit_pngScaledMalformed :: IO ()
unit_pngScaledMalformed = forM_ ["basn2c08", "basi2c08"] \name -> do
  valid <- B.readFile $ pngDir </> name <> ".png"
  let decode = sandboxedWith defaultLimits (const $ Right (11, 7))
  forM_ [B.take n valid | n <- [0 .. B.length valid - 5]] \input -> decode input >>= assertBool (name <> " truncated to " <> show (B.length input)) . isLeft
  forM_ [B.take n valid | n <- [B.length valid - 4 .. B.length valid]] \input -> decode input >>= assertBool (name <> " IEND CRC truncated to " <> show (B.length input)) . isRight

unit_pngChunks :: IO ()
unit_pngChunks = do
  let profile = fst $ B.unfoldrN 1048576 (\b -> Just (b, b + 1)) (0 :: Word8)
      pixels = idat (B.pack [0, 10, 20, 0, 30, 40])
      withTexts size = pngFile $ [ihdr 2 2 8 0] <> replicate 1000 (invalidText size) <> [pixels, iend]
      invalidText size = ("zTXt", "Comment\0\0" <> flipLastByte (BL.toStrict $ Z.compress $ BL.replicate size 0))
      flipLastByte input = flipByte (B.length input - 1) input
      decodeUnlimited input = decoded <$> decodeImageCounted unlimitedBudget (options defaultLimits {timeoutMs = 0} Right) input
  sandboxedWith defaultLimits Right (pngFile [ihdr 2 2 8 0, pixels, iend]) >>= (@?= Right ("RGB8", 2, 2, V.fromList [10, 10, 10, 20, 20, 20, 30, 30, 30, 40, 40, 40])) . fmap (samples . fst)
  sandboxedWith defaultLimits Right (pngFile [ihdr 2 2 8 0, iccp profile, pixels, iend]) >>= (@?= Right (Just profile)) . fmap (iccProfile . snd)
  sandboxedWith defaultLimits Right (pngFile [ihdr 2 2 8 0, iccp (B.replicate (1048576 + 1) 0), pixels, iend]) >>= (@?= Left "reached chunk/cache limits") . void
  decodeUnlimited (withTexts 524288) >>= assertBool "PNG with 1000 invalid zTXt chunks refused" . isRight
  decodeUnlimited (withTexts (524288 + 1)) >>= (@?= Left "reached chunk/cache limits") . void

unit_pngEncoded :: IO ()
unit_pngEncoded = do
  profile <- B.readFile $ jpegDir </> "test3.icc"
  forM_ [((37, 23), Just profile), ((64, 48), Nothing)] \(size@(w, h), icc) -> do
    let image = gradient size
    encoded <- either assertFailure pure =<< Spng.encodePng (Spng.EncodeOptions 6 True icc) image
    sandboxedWith defaultLimits Right encoded >>= (@?= Right (("RGBA8", w, h, imageData image), icc)) . fmap (bimap samples iccProfile)

unit_pngSizes :: IO ()
unit_pngSizes = do
  let input = pngFile [ihdr 2048 1024 8 0, idat (B.replicate (1024 * (1 + 2048)) 0), iend]
      decode limit = decodeImage (options defaultLimits (const $ Right (512, 256))) {maxPixels = limit} input
  decode (2048 * 1024) >>= (@?= Right (512, 256)) . fmap (\(_, image, _) -> dimensions image)
  decode (2048 * 1024 - 1) >>= (@?= Left "image is too large") . void
  suiteImage <- B.readFile $ pngDir </> "basn2c08.png"
  let sized size = fmap (dimensions . fst) <$> sandboxedWith defaultLimits size suiteImage
  sized (const $ Left "image does not fit") >>= (@?= Left "image does not fit")
  forM_ [(0, 32), (32, 0), (33, 32), (32, 33)] \size -> sized (const $ Right size) >>= (@?= Left "invalid decode options")
  sized (\(w, h) -> Right (w `div` 2, h)) >>= (@?= Right (16, 32))
  sandboxedWith defaultLimits Right (pngFile [ihdr 16384 16384 16 6, idat (B.replicate 2 0), iend]) >>= (@?= Left "image is too large") . void

unit_pngScaledMemory :: IO ()
unit_pngScaledMemory = forM_ limits \(input, size, refusedMB, decodedMB) -> do
  let decode memory = fmap (dimensions . fst) <$> sandboxedWith defaultLimits {memoryLimitMB = memory} (const $ Right size) input
  decode decodedMB >>= (@?= Right size)
  decode refusedMB >>= (@?= Left "image is too large")
  where
    limits =
      [ (blank, (2048, 2048), 16, 64)
      , (blank, (1024, 1024), 2, 16)
      , (blankInterlaced, (2048, 2048), 16, 64)
      , (blankInterlaced, (1024, 1024), 16, 64)
      ]
    blank = pngFile [ihdr 2048 2048 8 6, idat (B.replicate (2048 * (1 + 2048 * 4)) 0), iend]
    blankInterlaced = pngFile [interlaced (ihdr 2048 2048 8 6), idat (B.replicate (adam7Bytes 2048 2048 4) 0), iend]

unit_webpConformance :: IO ()
unit_webpConformance = do
  sums <- map md5Entry . lines . filter (/= '\r') . BC.unpack <$> webpTestFile "libwebp_tests.md5"
  let files = nub [file | (name, _) <- sums, let (file, ext) = splitAt (length name - 4) name, ext `elem` [".pam", ".ppm"]]
  length files @?= 96
  forM_ files \file ->
    webpTestFile file >>= sandboxedWith defaultLimits Right >>= \case
      Right (image, _) | Just (ext, netpbm) <- netpbmFile image -> assertEqual file (lookup (file <> ext) sums) (Just $ md5Hex netpbm)
      Right _ -> assertFailure $ file <> ": decoded neither as RGB8 nor as RGBA8"
      Left e -> assertFailure $ file <> ": " <> e
  where
    md5Entry line = let (md5, name) = break (== ' ') line in (drop 2 name, md5)

unit_webpSources :: IO ()
unit_webpSources =
  forM_ [("tall-lossless.webp", "tall-lossless.pam", fmap snd . netpbmFile), ("tall-lossy-alpha.webp", "tall-lossy-alpha.pgm", alphaFile)] \(file, source, decodedFile) -> do
    expected <- webpTestFile source
    webpTestFile file >>= sandboxedWith defaultLimits Right >>= \case
      Right (image, _) -> assertBool (file <> ": decoded pixels differ from " <> source) $ decodedFile image == Just expected
      Left e -> assertFailure $ file <> ": " <> e

unit_webpScaledSources :: IO ()
unit_webpScaledSources =
  forM_ [("tall-lossless.webp", premultiplied), ("tall-lossy-alpha.webp", \(PixelRGBA8 _ _ _ a) -> [fromIntegral a])] \(file, samplesOf) -> do
    webp <- webpTestFile file
    Right (ImageRGBA8 full, _) <- sandboxedWith defaultLimits Right webp
    Right (ImageRGBA8 half, _) <- sandboxedWith defaultLimits (\(w, h) -> Right (w `div` 2, h `div` 2)) webp
    (imageWidth half, imageHeight half) @?= (imageWidth full `div` 2, imageHeight full `div` 2)
    let average x y = map ((/ 4) . sum) $ transpose [samplesOf $ pixelAt full (2 * x + i) (2 * y + j) | i <- [0, 1], j <- [0, 1]]
        differences = [abs (e - d) | y <- [0 .. imageHeight half - 1], x <- [0 .. imageWidth half - 1], (e, d) <- zip (average x y) (samplesOf $ pixelAt half x y)]
    assertBool (file <> ": scaled samples differ from the averages of the full decode by more than 2") $ all (<= 2) differences
  where
    premultiplied (PixelRGBA8 r g b a) = [fromIntegral c * fromIntegral a / 255 | c <- [r, g, b]] <> [fromIntegral a :: Double]

unit_webpAnimation :: IO ()
unit_webpAnimation = do
  still <- webpTestFile "test.webp"
  small <- webpTestFile "small_31x13.webp"
  Right (ImageRGB8 frame, _) <- sandboxedWith defaultLimits Right still
  let webp = animation (160, 150) [((16, 8), (128, 128), still), ((0, 0), (31, 13), small)]
      expected = generateImage (canvasPixel frame) 160 150
      canvasPixel img x y
        | x >= 16 && x < 144 && y >= 8 && y < 136, PixelRGB8 r g b <- pixelAt img (x - 16) (y - 8) = PixelRGBA8 r g b 255
        | otherwise = PixelRGBA8 0 0 0 0
  sandboxedWith defaultLimits Right webp >>= (@?= Right ("RGBA8", 160, 150, imageData expected)) . fmap (samples . fst)

unit_webpScaledAnimation :: IO ()
unit_webpScaledAnimation = do
  small <- webpTestFile "small_31x13.webp"
  let webp = animation (37, 13) [((2, 0), (31, 13), small)]
  Right (ImageRGBA8 canvas, _) <- sandboxedWith defaultLimits (const $ Right (19, 7)) webp
  (imageWidth canvas, imageHeight canvas) @?= (19, 7)
  [a | y <- [0 .. 6], x <- [0 .. 18], let PixelRGBA8 _ _ _ a = pixelAt canvas x y] @?= [if x >= 1 && x <= 16 then 255 else 0 | _ <- [0 .. 6 :: Int], x <- [0 .. 18 :: Int]]

unit_webpMetadata :: IO ()
unit_webpMetadata = do
  still <- webpTestFile "test.webp"
  let profile = B.pack $ take 1001 $ cycle [0 .. 255]
      payload = B.pack $ take 101 $ cycle [255, 254 .. 0]
      webp flags = riff [vp8x flags (128, 128), chunk "ICCP" profile, B.drop 12 still, chunk "EXIF" payload]
  forM_ [(webp 0x28, Metadata (Just profile) (Just payload)), (webp 0, Metadata Nothing Nothing), (still, Metadata Nothing Nothing)] \(input, expected) ->
    sandboxedWith defaultLimits Right input >>= (@?= Right expected) . fmap snd

unit_webpLimits :: IO ()
unit_webpLimits = do
  small <- webpTestFile "small_1x1.webp"
  lossless <- webpTestFile "tall-lossless.webp"
  lossyAlpha <- webpTestFile "tall-lossy-alpha.webp"
  let canvas size = animation size [((0, 0), (1, 1), small)]
  forM_ [(2, 16, canvas (512, 512), "512x512 canvas of a lossy frame"), (16, 64, lossless, "1024x4096 lossless image"), (16, 64, lossyAlpha, "1024x4096 lossy image with alpha")] \(refusedMB, memoryMB, webp, image) -> do
    sandboxedWith defaultLimits {memoryLimitMB = memoryMB} Right webp >>= assertBool (image <> " refused within " <> show memoryMB <> " MiB") . isRight
    sandboxedWith defaultLimits {memoryLimitMB = refusedMB} Right webp >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right (canvas (16385, 16)) >>= (@?= Left "image side exceeds 16384") . void
  sandboxedWith defaultLimits {memoryLimitMB = 0} Right small >>= (@?= Left "invalid argument") . void
  sandboxedWith defaultLimits (const $ Left "size refused") small >>= (@?= Left "size refused") . void
  forM_ [(0, 1), (1, 0), (2, 1), (1, 2)] \size ->
    sandboxedWith defaultLimits (const $ Right size) small >>= (@?= Left "invalid decode options") . void
  sandboxedWith defaultLimits (const $ Right (4, 16)) lossless >>= assertBool "1024x4096 image refused at 4x16" . isRight
  forM_ [(3, 16), (4, 15)] \size ->
    sandboxedWith defaultLimits (const $ Right size) lossless >>= (@?= Left "invalid decode options") . void

unit_webpMemory :: IO ()
unit_webpMemory = do
  small <- webpTestFile "small_1x1.webp"
  let chunks = riff $ [vp8x 0 (1, 1)] <> replicate 1000000 (chunk "ABCD" "") <> [B.drop 12 small]
      decode memoryMB webp = decoded <$> decodeImageCounted unlimitedBudget (options defaultLimits {memoryLimitMB = memoryMB, timeoutMs = 0} Right) webp
  forM_ [(huffmanGroups 65536, "65536 Huffman groups", 256, 1024), (chunks, "1000000 chunks", 16, 256)] \(webp, image, refusedMB, memoryMB) -> do
    decode refusedMB webp >>= (@?= Left "image is too large") . void
    decode memoryMB webp >>= assertBool (image <> " refused within " <> show memoryMB <> " MiB") . isRight

unit_webpMalformed :: IO ()
unit_webpMalformed = do
  still <- webpTestFile "test.webp"
  let riffSizeAbove = B.take 4 still <> le 4 (B.length still - 7) <> B.drop 8 still
      notWebp = "RIFF" <> le 4 24 <> "WAVEfmt " <> B.replicate 16 0
      refused message input = sandboxedWith defaultLimits Right input >>= (@?= Left message) . void
  forM_ (["", notWebp] <> [B.take n still | n <- [1 .. 11]]) $ refused "unsupported image format"
  forM_ (riffSizeAbove : [B.take n still | n <- [12 .. B.length still - 1]]) $ refused "invalid WebP container"

unit_limits :: IO ()
unit_limits = do
  png <- largePng
  sandboxedWith defaultLimits {memoryLimitMB = 16} Right png >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right png >>= assertBool "decoded within 256 MiB" . not . isLeft
  let rgb = generateImage (\x y -> PixelRGB8 (fromIntegral x) (fromIntegral y) (fromIntegral $ x + y)) 2000 1000
  progressive <- turboJpeg TJ2.TJPF_RGB TJ2.TJSAMP_444 TJ2.TJFLAG_PROGRESSIVE (2000, 1000) (imageData rgb)
  sandboxedWith defaultLimits {memoryLimitMB = 16} Right progressive >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right progressive >>= assertBool "progressive JPEG decoded within 256 MiB" . not . isLeft
  sandboxedWith defaultLimits {timeoutMs = 1} Right png >>= (@?= Left "deadline exceeded") . void
  counted <- decodeImageCounted defaultBudget {base = 1000, perByte = 0, perPixel = const 0} (options defaultLimits Right) png
  void (decoded counted) @?= Left "budget exceeded"
  sandboxedWith defaultLimits (\(w, h) -> Right (w + 1, h)) png >>= (@?= Left "invalid decode options") . void
  jpeg <- B.readFile $ jpegDir </> "testorig.jpg"
  sandboxedWith defaultLimits (\(w, h) -> Right (w - 1, h)) jpeg >>= (@?= Left "invalid decode options") . void
  decodeImage (options defaultLimits Right) {maxPixels = maxBound} (jpegOfSize (37838, 37838) jpeg) >>= (@?= Left "image is too large") . void
  sandboxedWith defaultLimits Right "GIF89a" >>= (@?= Left "unsupported image format") . void
  ok <- decodeImageCounted defaultBudget (options defaultLimits Right) jpeg
  assertBool "iterations counted" $ iterations ok > 0
  (\(header, _, _) -> header) <$> decoded ok @?= Right (ImageHeader JPEG 227 149)

unit_traps :: IO ()
unit_traps = do
  loadSandboxByte defaultLimits {memoryLimitMB = 16} 0 >>= (@?= Right 0)
  loadSandboxByte defaultLimits {memoryLimitMB = 16} maxBound >>= (@?= Left "sandbox trap 1")
  treeSandbox defaultLimits {memoryLimitMB = 16} maxBound 200 >>= (@?= Left "sandbox trap 10")

unit_moduleOutputChecks :: IO ()
unit_moduleOutputChecks = do
  header [0, 1, 100, 200] "" >>= (@?= Right (ImageHeader JPEG 100 200))
  header [at + 16, 1, 1, 1] "unsupported image format\0" >>= (@?= Left "unsupported image format")
  forM_ [[0, 0, 1, 1], [0, 4, 1, 1], [0, 3, 0, 1], [0, 3, 65536, 1], [0, 3, 1, 0], [0, 3, 1, 65536], [maxBound, 1, 1, 1], [at + 16, 1, 1, 1]] \fields ->
    header fields "\0" >>= (@?= Left "invalid sandbox output")
  readSandboxHeader limits maxBound (words32 [0, 1, 1, 1]) >>= (@?= Left "invalid sandbox output")
  forM_ [(1, 1), (1, 2), (1, 4), (2, 2), (2, 3), (3, 2), (3, 3)] \(format, layout) ->
    output 0 format (2, 3) [0, 2, 3, layout, pixels, 0, 0, 0, 0] "" >>= (@?= Right ())
  output 16 3 (2, 3) [0, 2, 3, 2, pixels, pixels, 16, pixels, 16] "" >>= (@?= Right ())
  output 0 1 (2, 3) [at + 36, 2, 3, 2, pixels, 0, 0, 0, 0] "invalid decode options\0" >>= (@?= Left "invalid decode options")
  forM_
    [ (0, 1, (2, 3), [0, 2, 3, 3, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 1, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 4, pixels, 0, 0, 0, 0])
    , (0, 3, (2, 3), [0, 2, 3, 1, pixels, 0, 0, 0, 0])
    , (0, 3, (2, 3), [0, 2, 3, 4, pixels, 0, 0, 0, 0])
    , (0, 1, (2, 3), [0, 2, 3, 0, pixels, 0, 0, 0, 0])
    , (0, 1, (2, 3), [0, 2, 3, 5, pixels, 0, 0, 0, 0])
    , (0, 2, (3, 3), [0, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 2), [0, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 2, maxBound - 8, 0, 0, 0, 0])
    , (0, 3, (65535, 65535), [0, 65535, 65535, 3, pixels, 0, 0, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 2, pixels, pixels, 64 * 1048576 + 1, 0, 0])
    , (0, 2, (2, 3), [0, 2, 3, 2, pixels, maxBound, 16, 0, 0])
    , (15, 3, (2, 3), [0, 2, 3, 2, pixels, 0, 0, pixels, 16])
    , (16, 3, (2, 3), [0, 2, 3, 2, pixels, 0, 0, maxBound, 16])
    , (0, 1, (2, 3), [maxBound, 2, 3, 2, pixels, 0, 0, 0, 0])
    , (0, 1, (2, 3), [at + 36, 2, 3, 2, pixels, 0, 0, 0, 0])
    ]
    \(size, format, request, fields) -> output size format request fields "\0" >>= (@?= Left "invalid sandbox output")
  readSandboxOutput limits 0 2 (2, 3) maxBound (words32 [0, 2, 3, 2, pixels, 0, 0, 0, 0]) >>= (@?= Left "invalid sandbox output")
  where
    limits = defaultLimits {memoryLimitMB = 16}
    at = 65536
    pixels = at + 64
    header fields text = readSandboxHeader limits at (words32 fields <> text)
    output size format request fields text = readSandboxOutput limits size format request at (words32 fields <> text)
    words32 = foldMap (le 4 . fromIntegral)

unit_neverEnding :: IO ()
unit_neverEnding = do
  (budget, t1) <- timed $ spinSandbox defaultLimits {timeoutMs = 0} 100000000
  budget @?= Left "budget exceeded"
  assertBool ("budget stop after " <> show t1) $ t1 < 10
  (deadline, t2) <- timed $ spinSandbox defaultLimits {timeoutMs = 100} maxBound
  deadline @?= Left "deadline exceeded"
  assertBool ("deadline stop after " <> show t2) $ t2 >= 0.1 && t2 < 1
  (recursion, t3) <- timed $ treeSandbox defaultLimits {timeoutMs = 0} 1000000 30
  recursion @?= Left "budget exceeded"
  assertBool ("recursion stop after " <> show t3) $ t3 < 1
  (recursionDeadline, t4) <- timed $ treeSandbox defaultLimits {timeoutMs = 100} maxBound 30
  recursionDeadline @?= Left "deadline exceeded"
  assertBool ("recursion deadline stop after " <> show t4) $ t4 >= 0.1 && t4 < 1

unit_concurrent :: IO ()
unit_concurrent = do
  inputs <- mapM B.readFile . take 8 =<< testFiles pngDir ".png"
  expected <- forM inputs \input -> fmap (samples . fst) <$> sandboxedWith defaultLimits Right input
  results <- replicateM 8 do
    done <- newEmptyMVar
    _ <- forkIO $ putMVar done =<< forM [1 :: Int .. 40] \i ->
      if even i
        then (== Left "sandbox trap 1") <$> loadSandboxByte defaultLimits {memoryLimitMB = 16} maxBound
        else (== expected) <$> forM inputs \input -> fmap (samples . fst) <$> sandboxedWith defaultLimits Right input
    pure done
  forM_ results \done -> takeMVar done >>= assertBool "every trap and decode as expected" . and

jpegDir, pngDir :: FilePath
jpegDir = "../jpeg-turbo/cbits/mozjpeg/testimages"
pngDir = "../JuicyPixels-spng/cbits/libspng/tests/images"

maxImagePixels :: Int
maxImagePixels = 2 ^ (28 :: Int)

testFiles :: FilePath -> String -> IO [FilePath]
testFiles dir ext = map (dir </>) . sort . filter (ext `isSuffixOf`) <$> listDirectory dir

webpTestFile :: FilePath -> IO ByteString
webpTestFile name = B.readFile . (</> name) =<< getEnv "WEBP_TEST_DATA"

options :: Limits -> ((Int, Int) -> Either String (Int, Int)) -> DecodeOptions
options l size = DecodeOptions {limits = l, maxPixels = maxImagePixels, outputSize = size . headerSize}

sandboxedWith :: Limits -> ((Int, Int) -> Either String (Int, Int)) -> ByteString -> IO (Either String (DynamicImage, Metadata))
sandboxedWith l size input = fmap withoutHeader <$> decodeImage (options l size) input

withoutHeader :: (ImageHeader, DynamicImage, Metadata) -> (DynamicImage, Metadata)
withoutHeader (_, img, metadata) = (img, metadata)

headerSize :: ImageHeader -> (Int, Int)
headerSize ImageHeader {width, height} = (width, height)

samples :: DynamicImage -> Samples
samples = \case
  ImageY8 (Image w h v) -> ("Y8", w, h, v)
  ImageRGB8 (Image w h v) -> ("RGB8", w, h, v)
  ImageRGBA8 (Image w h v) -> ("RGBA8", w, h, v)
  ImageCMYK8 (Image w h v) -> ("CMYK8", w, h, v)
  _ -> ("other", 0, 0, V.empty)

dimensions :: DynamicImage -> (Int, Int)
dimensions image = let (_, w, h, _) = samples image in (w, h)

pngSuite :: [(String, Bool)]
pngSuite =
  [ ("basn0g08", False)
  , ("basn0g16", False)
  , ("basn4a08", True)
  , ("basn4a16", True)
  , ("basn2c08", False)
  , ("basn2c16", False)
  , ("basn6a08", True)
  , ("basn6a16", True)
  , ("basn3p08", False)
  , ("tbbn3p08", True)
  , ("tp1n3p08", True)
  , ("basi0g08", False)
  , ("basi2c08", False)
  , ("basi3p08", False)
  , ("basi4a08", True)
  , ("basi6a16", True)
  ]

fnv1a :: Word64 -> Word8 -> Word64
fnv1a h b = (h `xor` fromIntegral b) * 1099511628211

fnvOffset :: Word64
fnvOffset = 14695981039346656037

areaAverage :: Int -> (Int, Int) -> (Int, Int) -> V.Vector Word8 -> V.Vector Word8
areaAverage channels (sourceWidth, sourceHeight) (width', height') pixels = V.fromList $ concat [pixel x' y' | y' <- [0 .. height' - 1], x' <- [0 .. width' - 1]]
  where
    pixel x' y' = map (fromInteger . rounded) $ take 3 [(colour c, if channels == 4 then weight else area) | c <- [0 ..]] <> [(weight, area) | channels == 4]
      where
        covered = [(x, y, wx * wy) | (x, wx) <- overlaps sourceWidth width' x', (y, wy) <- overlaps sourceHeight height' y']
        sample x y c = toInteger $ pixels V.! ((y * sourceWidth + x) * channels + c)
        alpha x y = if channels == 4 then sample x y 3 else 1
        colour c = sum [sample x y c * alpha x y * w | (x, y, w) <- covered]
        weight = sum [alpha x y * w | (x, y, w) <- covered]
    area = toInteger $ sourceWidth * sourceHeight
    rounded (s, d) = if d == 0 then 0 else (s + d `div` 2) `div` d
    overlaps side side' i = [(x, toInteger overlap) | x <- [0 .. side - 1], let overlap = min ((x + 1) * side') ((i + 1) * side) - max (x * side') (i * side), overlap > 0]

gradient :: (Int, Int) -> Image PixelRGBA8
gradient (w, h) = generateImage (\x y -> PixelRGBA8 (fromIntegral $ x * 7 + y * 3) (fromIntegral $ x * y) (fromIntegral $ x + y * 11) (fromIntegral $ x * 5 + y * 13)) w h

adam7Passes :: [(Int, Int, Int, Int)]
adam7Passes = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]

adam7Bytes :: Int -> Int -> Int -> Int
adam7Bytes columns rows pixelBytes = sum [h * (1 + w * pixelBytes) | (x0, y0, dx, dy) <- adam7Passes, let w = (columns - x0 + dx - 1) `div` dx, let h = (rows - y0 + dy - 1) `div` dy, w > 0, h > 0]

adam7Png :: Int -> Int -> (Int -> Int -> [Word8]) -> ByteString
adam7Png columns rows pixel = pngFile [interlaced (ihdr (fromIntegral columns) (fromIntegral rows) 8 6), idat scanlines, iend]
  where
    scanlines = B.pack $ concat [0 : concatMap (`pixel` y) [x0, x0 + dx .. columns - 1] | (x0, y0, dx, dy) <- adam7Passes, x0 < columns, y <- [y0, y0 + dy .. rows - 1]]

plainPng :: Int -> Int -> (Int -> Int -> [Word8]) -> ByteString
plainPng columns rows pixel = pngFile [ihdr (fromIntegral columns) (fromIntegral rows) 8 6, idat scanlines, iend]
  where
    scanlines = B.pack $ concat [0 : concatMap (`pixel` y) [0 .. columns - 1] | y <- [0 .. rows - 1]]

interlaced :: (ByteString, ByteString) -> (ByteString, ByteString)
interlaced (name, body) = (name, B.init body <> "\1")

pngFile :: [(ByteString, ByteString)] -> ByteString
pngFile chunks = "\x89PNG\r\n\x1a\n" <> foldMap pngChunk chunks
  where
    pngChunk (name, body) = word32 (fromIntegral $ B.length body) <> name <> body <> word32 (crc32 $ name <> body)

ihdr :: Word32 -> Word32 -> Word8 -> Word8 -> (ByteString, ByteString)
ihdr columns rows depth colorType = ("IHDR", word32 columns <> word32 rows <> B.pack [depth, colorType, 0, 0, 0])

idat :: ByteString -> (ByteString, ByteString)
idat scanlines = ("IDAT", BL.toStrict $ Z.compress $ BL.fromStrict scanlines)

iccp :: ByteString -> (ByteString, ByteString)
iccp profile = ("iCCP", "Display P3\0\0" <> BL.toStrict (Z.compress $ BL.fromStrict profile))

iend :: (ByteString, ByteString)
iend = ("IEND", "")

word32 :: Word32 -> ByteString
word32 = BL.toStrict . BB.toLazyByteString . BB.word32BE

crc32 :: ByteString -> Word32
crc32 = complement . B.foldl' (\c b -> iterate step (c `xor` fromIntegral b) !! 8) 0xffffffff
  where
    step c = if testBit c 0 then 0xedb88320 `xor` shiftR c 1 else shiftR c 1

flipByte :: Int -> ByteString -> ByteString
flipByte i input = B.take i input <> B.singleton (complement $ B.index input i) <> B.drop (i + 1) input

jpegImage :: Image PixelRGB8
jpegImage = generateImage (\x y -> PixelRGB8 (fromIntegral x) (fromIntegral y) (fromIntegral (x * y))) 37 23

markerOffset :: ByteString -> ByteString -> Int
markerOffset marker = B.length . fst . B.breakSubstring marker

patch :: Int -> [Word8] -> ByteString -> ByteString
patch offset patched input = B.take offset input <> B.pack patched <> B.drop (offset + length patched) input

cJpeg :: (Ptr (Ptr CUChar) -> IO CULong) -> IO ByteString
cJpeg make = alloca \jpegPtr -> do
  size <- make jpegPtr
  jpeg <- peek jpegPtr
  B.packCStringLen (castPtr jpeg, fromIntegral size) `finally` free jpeg

foreign import ccall "progressive_jpeg" progressiveJpeg :: Ptr (Ptr CUChar) -> IO CULong

foreign import ccall "lossless_jpeg" losslessJpeg :: Ptr (Ptr CUChar) -> IO CULong

jpegOfSize :: (Int, Int) -> ByteString -> ByteString
jpegOfSize (w, h) jpeg = go 2
  where
    go i
      | B.index jpeg (i + 1) `elem` [0xC0, 0xC1, 0xC2] = B.take (i + 5) jpeg <> be16 h <> be16 w <> B.drop (i + 9) jpeg
      | otherwise = go (i + 2 + 256 * fromIntegral (B.index jpeg (i + 2)) + fromIntegral (B.index jpeg (i + 3)))
    be16 v = B.pack [fromIntegral (v `shiftR` 8), fromIntegral v]

largePng :: IO ByteString
largePng = either fail pure =<< Spng.encodePng (Spng.EncodeOptions 1 False Nothing) image
  where
    image = generateImage (\x y -> PixelRGBA8 (fromIntegral x) (fromIntegral y) 0 255) 4096 4096

turboJpeg :: TJ2.TJPF -> TJ2.TJSAMP -> TJ2.TJFLAG -> (Int, Int) -> V.Vector Word8 -> IO ByteString
turboJpeg pixelFormat subsamp flags (w, h) pixels =
  bracket TJ2.tjInitCompress TJ2.tjDestroy \tj -> with nullPtr \jpegPtr -> with 0 \sizePtr -> V.unsafeWith pixels \source -> do
    rc <- TJ2.tjCompress2 tj (castPtr source) (fromIntegral w) 0 (fromIntegral h) pixelFormat jpegPtr sizePtr subsamp 90 flags
    jpeg <- peek jpegPtr
    size <- peek sizePtr
    bytes <- if rc == 0 then B.packCStringLen (castPtr jpeg, fromIntegral size) else pure B.empty
    TJ2.tjFree jpeg
    if rc == 0 then pure bytes else assertFailure "JPEG encoding failed"

netpbmFile :: DynamicImage -> Maybe (String, ByteString)
netpbmFile = \case
  ImageRGB8 Image {imageWidth, imageHeight, imageData} ->
    Just (".ppm", BC.pack ("P6\n" <> show imageWidth <> " " <> show imageHeight <> "\n255\n") <> bytes imageData)
  ImageRGBA8 Image {imageWidth, imageHeight, imageData} ->
    Just (".pam", BC.pack ("P7\nWIDTH " <> show imageWidth <> "\nHEIGHT " <> show imageHeight <> "\nDEPTH 4\nMAXVAL 255\nTUPLTYPE RGB_ALPHA\nENDHDR\n") <> bytes imageData)
  _ -> Nothing

alphaFile :: DynamicImage -> Maybe ByteString
alphaFile = \case
  ImageRGBA8 Image {imageWidth, imageHeight, imageData} ->
    Just $ BC.pack ("P5\n" <> show imageWidth <> " " <> show imageHeight <> "\n255\n") <> bytes (V.generate (imageWidth * imageHeight) \i -> imageData V.! (4 * i + 3))
  _ -> Nothing

bytes :: V.Vector Word8 -> ByteString
bytes v = let (pixels, size) = V.unsafeToForeignPtr0 v in BI.fromForeignPtr pixels 0 size

md5Hex :: ByteString -> String
md5Hex = BC.unpack . BL.toStrict . BB.toLazyByteString . BB.byteStringHex . MD5.hash

animation :: (Int, Int) -> [((Int, Int), (Int, Int), ByteString)] -> ByteString
animation size frames = riff $ [vp8x 0x12 size, chunk "ANIM" (le 4 0 <> le 2 0)] <> map anmf frames
  where
    anmf ((x, y), (w, h), still) = chunk "ANMF" $ le 3 (x `div` 2) <> le 3 (y `div` 2) <> le 3 (w - 1) <> le 3 (h - 1) <> le 3 100 <> "\0" <> B.drop 12 still

huffmanGroups :: Int -> ByteString
huffmanGroups groups = riff [chunk "VP8L" $ bits stream <> B.replicate 8 0]
  where
    side = 1024
    stream =
      [(0x2f, 8), (side - 1, 14), (side - 1, 14), (1, 1), (0, 3)]
        <> transform 0
        <> transform 1
        <> [(0, 1), (0, 1), (1, 1), (0, 3), (0, 1)]
        <> byteCode
        <> byteCode
        <> concatMap simpleCode [0, 0, 0]
        <> concat [[(reversed (g .&. 0xff), 8), (reversed (g `shiftR` 8), 8)] | i <- [0 .. (side `div` 4) ^ (2 :: Int) - 1], let g = i `mod` groups]
        <> concatMap (trivialGroup . (.&. 0xff)) [0 .. groups - 1]
    transform t = [(1, 1), (t, 2), (0, 3), (0, 1)] <> trivialGroup 0
    trivialGroup green = concatMap simpleCode [green, 64, 32, 255, 0]
    simpleCode symbol = [(1, 1), (0, 1), (1, 1), (symbol, 8)]
    byteCode =
      [(0, 1), (8, 4)]
        <> [(fromEnum (s == 8 || s == 16), 3) | s <- [17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8 :: Int]]
        <> [(1, 1), (2, 3), (42, 6), (0, 1)]
        <> concat (replicate 42 [(1, 1), (3, 2)])
        <> [(1, 1), (0, 2)]
    reversed v = foldl (\r i -> r .|. (((v `shiftR` i) .&. 1) `shiftL` (7 - i))) 0 [0 .. 7]

bits :: [(Int, Int)] -> ByteString
bits = B.pack . go (0 :: Word64) (0 :: Int)
  where
    go acc n fields
      | n >= 8 = fromIntegral acc : go (acc `shiftR` 8) (n - 8) fields
      | otherwise = case fields of
          (v, k) : rest -> go (acc .|. (fromIntegral v `shiftL` n)) (n + k) rest
          [] -> [fromIntegral acc | n > 0]

riff :: [ByteString] -> ByteString
riff chunks = "RIFF" <> le 4 (4 + B.length body) <> "WEBP" <> body
  where
    body = B.concat chunks

vp8x :: Word8 -> (Int, Int) -> ByteString
vp8x flags (w, h) = chunk "VP8X" $ B.pack [flags, 0, 0, 0] <> le 3 (w - 1) <> le 3 (h - 1)

chunk :: ByteString -> ByteString -> ByteString
chunk fourcc payload = fourcc <> le 4 (B.length payload) <> payload <> B.replicate (B.length payload `mod` 2) 0

le :: Int -> Int -> ByteString
le n v = B.pack [fromIntegral (v `shiftR` (8 * i)) | i <- [0 .. n - 1]]

timed :: IO a -> IO (a, Double)
timed action = do
  start <- getMonotonicTimeNSec
  result <- action
  end <- getMonotonicTimeNSec
  pure (result, fromIntegral (end - start) / 1e9)
